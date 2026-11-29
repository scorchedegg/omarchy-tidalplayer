#version 440

layout(location = 0) in vec2 qt_TexCoord0;
layout(location = 0) out vec4 fragColor;

layout(std140, binding = 0) uniform buf {
    mat4 qt_Matrix;
    float qt_Opacity;
    float uTime;
    float uSpin;
    float uBass;
    float uMid;
    float uTreble;
    float uEnergy;
    float uBeat;
    float uTiltX;
    float uTiltY;
    float uHover;
    float uPad;
    float uRadius;
    float uCoverSize;
    vec4 uAccent;
    vec4 uFg;
    vec4 uBands0;
    vec4 uBands1;
    vec4 uBands2;
    vec4 uBands3;
};

layout(binding = 1) uniform sampler2D source;

float getBand(float i) {
    if (i < 0.5)  return uBands0.x;
    if (i < 1.5)  return uBands0.y;
    if (i < 2.5)  return uBands0.z;
    if (i < 3.5)  return uBands0.w;
    if (i < 4.5)  return uBands1.x;
    if (i < 5.5)  return uBands1.y;
    if (i < 6.5)  return uBands1.z;
    if (i < 7.5)  return uBands1.w;
    if (i < 8.5)  return uBands2.x;
    if (i < 9.5)  return uBands2.y;
    if (i < 10.5) return uBands2.z;
    if (i < 11.5) return uBands2.w;
    if (i < 12.5) return uBands3.x;
    if (i < 13.5) return uBands3.y;
    if (i < 14.5) return uBands3.z;
    return uBands3.w;
}

float sampleSpectrum(float t) {
    float f = clamp(t, 0.0, 1.0) * 15.0;
    float i0 = floor(f);
    float i1 = min(15.0, i0 + 1.0);
    return mix(getBand(i0), getBand(i1), fract(f));
}

void main() {
    float scale = max(0.001, 0.5 - uPad);
    vec2 p = (qt_TexCoord0 - 0.5) / scale;
    float px = 2.0 / max(uCoverSize, 1.0);

    float r = length(p);
    float angle = atan(p.y, p.x);
    float aa = px * 0.9;

    // Breathing circular cover portal at the center.
    float portalR = 0.62 + 0.058 * uBass + 0.032 * uBeat;

    // Sample cover perimeter color at this angle.
    vec2 dir = r > 1e-4 ? (p / r) : vec2(1.0, 0.0);
    vec3 rimArt = texture(source, clamp(dir * 0.43 + 0.5, 0.02, 0.98)).rgb;
    float lum = dot(rimArt, vec3(0.299, 0.587, 0.114));
    vec3 rayCol = clamp(mix(vec3(lum), rimArt, 1.50) * 1.22 + 0.06, 0.0, 1.0);
    rayCol = mix(rayCol, uAccent.rgb, 0.14);

    // Soft ambient radial bloom that fades smoothly well inside the bleed area.
    float bloomFade = 1.0 - smoothstep(1.06, 1.28, r);
    float bloom = exp(-pow(max(0.0, r - portalR) / (0.14 + 0.12 * uEnergy), 2.0)) * bloomFade;
    float bloomA = bloom * clamp(0.12 + 0.30 * uEnergy + 0.18 * uBeat, 0.0, 0.64);
    vec4 outPremul = vec4(rayCol * bloomA, bloomA);

    // 64 radial acoustic spectrum rays orbiting gently around the portal.
    // Uses exact analytical pixel width `px` instead of `fwidth` to prevent
    // 1px quad-boundary discontinuity lines between adjacent angular cells.
    const float NUM_RAYS = 64.0;
    float rotA = angle - uTime * 0.08;
    float normA = fract(rotA / 6.2831853);
    float rayPos = normA * NUM_RAYS;
    float rayIdx = floor(rayPos);
    float rayFrac = fract(rayPos) - 0.5;

    float mirrorT = abs(fract((rayIdx + 0.5) / NUM_RAYS * 2.0) * 2.0 - 1.0);
    float amp = sampleSpectrum(pow(mirrorT, 0.85));

    float innerStart = portalR + 0.026;
    float rayLen = 0.042 + amp * 0.38 + uBeat * 0.055;
    float outerEnd = min(1.22, innerStart + rayLen);

    float arcW = abs(rayFrac) * (6.2831853 * max(r, innerStart) / NUM_RAYS);
    float halfRayW = 0.0125;
    float radialCenter = 0.5 * (innerStart + outerEnd);
    float radialHalf = 0.5 * (outerEnd - innerStart);
    vec2 rayLocal = vec2(arcW, abs(r - radialCenter));
    vec2 rayBox = vec2(halfRayW, radialHalf);
    vec2 qRay = rayLocal - rayBox + halfRayW;
    float dRay = min(max(qRay.x, qRay.y), 0.0) + length(max(qRay, 0.0)) - halfRayW;

    float rayAA = px * 0.95;
    float rayMask = 1.0 - smoothstep(-rayAA, rayAA, dRay);

    if (rayMask > 0.001) {
        float radialProgress = clamp((r - innerStart) / max(0.01, outerEnd - innerStart), 0.0, 1.0);
        vec3 litRay = mix(rayCol * 0.88, rayCol * 1.28 + vec3(0.14), radialProgress * (0.4 + 0.6 * amp));
        // Gentle fade near the far bleed tip so even max peaks never clip harshly.
        float tipFade = 1.0 - smoothstep(1.16, 1.26, r);
        float rayAlpha = rayMask * tipFade * (0.58 + 0.42 * amp);
        vec4 rayPremul = vec4(litRay * rayAlpha, rayAlpha);
        outPremul = rayPremul + outPremul * (1.0 - rayAlpha);
    }

    // Subtle circular shadow directly under the cover portal.
    float shadR = length(p - vec2(0.0, 0.022));
    float shadA = (1.0 - smoothstep(portalR - 0.04, portalR + 0.065, shadR)) * 0.36;
    outPremul = vec4(0.0, 0.0, 0.0, shadA) + outPremul * (1.0 - shadA);

    // Crisp circular cover portal.
    float portalMask = 1.0 - smoothstep(portalR - aa, portalR + aa, r);
    if (portalMask > 0.001) {
        float zoom = 1.0 / (1.0 + 0.045 * uBass);
        vec2 artUV = clamp((p / portalR) * zoom * 0.5 + 0.5, 0.0, 1.0);
        vec3 col = texture(source, artUV).rgb;

        float rim = smoothstep(portalR - px * 2.5, portalR - px * 0.35, r) * portalMask;
        float glint = 0.22 + 0.24 * max(0.0, cos(angle + 0.85)) + 0.24 * uBeat;
        col = mix(col, mix(uFg.rgb, rayCol, 0.45), rim * glint);

        vec4 portalPremul = vec4(col * portalMask, portalMask);
        outPremul = portalPremul + outPremul * (1.0 - portalMask);
    }

    fragColor = outPremul * qt_Opacity;
}
