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

float smin(float a, float b, float k) {
    float h = clamp(0.5 + 0.5 * (b - a) / k, 0.0, 1.0);
    return mix(b, a, h) - k * h * (1.0 - h);
}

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

// Local organic boundary radius at angle `a` (shared by SDF and elastic UV warp
// so the artwork stretches, compresses, and bulges WITH the liquid surface).
float blobRadiusAt(float a) {
    float specPos = abs(a) / 3.14159265;
    float bandVal = sampleSpectrum(specPos * 0.85);

    float t = uTime;
    float h1 = sin(a * 3.0 + t * 1.25) * (0.036 + 0.095 * uBass);
    float h2 = cos(a * 5.0 - t * 1.85) * (0.020 + 0.075 * uMid);
    float h3 = sin(a * 7.0 + t * 2.55) * (0.010 + 0.048 * uTreble);
    float freqBump = bandVal * 0.14;

    return 0.74 + 0.13 * uBass + 0.07 * uBeat + h1 + h2 + h3 + freqBump;
}

vec2 dropPos0() {
    float t = uTime;
    float a = t * 0.56 + 0.40;
    float d = 0.68 + 0.25 * (0.5 + 0.5 * sin(t * 1.10)) + 0.10 * uMid;
    return vec2(cos(a), sin(a)) * d;
}

vec2 dropPos1() {
    float t = uTime;
    float a = t * -0.45 + 1.97;
    float d = 0.68 + 0.25 * (0.5 + 0.5 * sin(t * 1.45 + 2.1)) + 0.10 * uMid;
    return vec2(cos(a), sin(a)) * d;
}

vec2 dropPos2() {
    float t = uTime;
    float a = t * 0.69 + 3.54;
    float d = 0.68 + 0.25 * (0.5 + 0.5 * sin(t * 1.80 + 4.2)) + 0.10 * uMid;
    return vec2(cos(a), sin(a)) * d;
}

vec2 dropPos3() {
    float t = uTime;
    float a = t * -0.61 + 5.11;
    float d = 0.68 + 0.25 * (0.5 + 0.5 * sin(t * 2.15 + 6.3)) + 0.10 * uMid;
    return vec2(cos(a), sin(a)) * d;
}

float liquidField(vec2 p) {
    float a = atan(p.y, p.x);
    float r = length(p);
    float d = r - blobRadiusAt(a);

    d = smin(d, length(p - dropPos0()) - (0.105 + 0.075 * uBands0.z + 0.035 * uBeat), 0.19);
    d = smin(d, length(p - dropPos1()) - (0.105 + 0.075 * uBands1.y + 0.035 * uBeat), 0.19);
    d = smin(d, length(p - dropPos2()) - (0.105 + 0.075 * uBands2.x + 0.035 * uBeat), 0.19);
    d = smin(d, length(p - dropPos3()) - (0.105 + 0.075 * uBands2.w + 0.035 * uBeat), 0.19);

    if (uHover > 0.01) {
        vec2 ptr = vec2(uTiltX, uTiltY) * 0.78;
        d = smin(d, length(p - ptr) - (0.16 * uHover), 0.20);
    }

    return d;
}

void main() {
    float scale = max(0.001, 0.5 - uPad);
    vec2 p = (qt_TexCoord0 - 0.5) / scale;
    float px = 2.0 / max(uCoverSize, 1.0);

    float d = liquidField(p);
    float liqAA = px * 0.95;
    float liqMask = 1.0 - smoothstep(-liqAA, liqAA, d);

    if (liqMask < 0.001) {
        fragColor = vec4(0.0);
        return;
    }

    float eps = 0.010;
    vec2 grad = normalize(vec2(
        liquidField(p + vec2(eps, 0.0)) - liquidField(p - vec2(eps, 0.0)),
        liquidField(p + vec2(0.0, eps)) - liquidField(p - vec2(0.0, eps))
    ) + 1e-5);

    // 1. Elastic radial mapping: the cover artwork physically stretches outward
    // into every pulsing lobe and contracts inward in troughs.
    float a = atan(p.y, p.x);
    float r = length(p);
    float localR = blobRadiusAt(a);
    float restR = 0.76;
    // Blend smoothly from gentler stretch near the center to full elastic stretch toward the rim.
    float radialWeight = smoothstep(0.0, 0.70, r);
    float stretchScale = mix(1.0, restR / max(0.38, localR), radialWeight * 0.88);
    vec2 warpedP = p * stretchScale;

    // 2. Surface-tension pull: orbiting droplets drag the painted artwork with them.
    vec2 c0 = dropPos0();
    vec2 c1 = dropPos1();
    vec2 c2 = dropPos2();
    vec2 c3 = dropPos3();
    vec2 pull = vec2(0.0);
    vec2 v0 = p - c0; pull -= v0 * exp(-dot(v0, v0) * 5.2) * 0.36;
    vec2 v1 = p - c1; pull -= v1 * exp(-dot(v1, v1) * 5.2) * 0.36;
    vec2 v2 = p - c2; pull -= v2 * exp(-dot(v2, v2) * 5.2) * 0.36;
    vec2 v3 = p - c3; pull -= v3 * exp(-dot(v3, v3) * 5.2) * 0.36;
    if (uHover > 0.01) {
        vec2 vp = p - vec2(uTiltX, uTiltY) * 0.78;
        pull -= vp * exp(-dot(vp, vp) * 4.5) * 0.32 * uHover;
    }
    warpedP += pull;

    // 3. Organic internal fluid swirl (marbled liquid flow driven by audio mids/energy).
    float t = uTime;
    float swirlAmt = 0.014 + 0.068 * uMid + 0.036 * uBeat;
    vec2 flow = vec2(
        sin(warpedP.y * 3.6 + t * 1.55) + 0.5 * cos(warpedP.x * 5.2 - t * 2.1),
        cos(warpedP.x * 3.6 - t * 1.40) + 0.5 * sin(warpedP.y * 5.2 + t * 1.9)
    ) * swirlAmt;
    warpedP += flow;

    // 4. Curved 3D dome lens refraction across the whole liquid volume (strongest near rim).
    float depth = clamp(-d / 0.42, 0.0, 1.0);
    float domeSlope = pow(1.0 - depth, 1.45);
    vec2 refractShift = -grad * domeSlope * (0.095 + 0.040 * uBass);

    // Subtle chromatic dispersion on steep liquid curves.
    vec2 uvR = clamp(((warpedP + refractShift * 1.15) / 0.92) * 0.5 + 0.5, 0.002, 0.998);
    vec2 uvG = clamp(((warpedP + refractShift)        / 0.92) * 0.5 + 0.5, 0.002, 0.998);
    vec2 uvB = clamp(((warpedP + refractShift * 0.85) / 0.92) * 0.5 + 0.5, 0.002, 0.998);
    vec3 col = vec3(
        texture(source, uvR).r,
        texture(source, uvG).g,
        texture(source, uvB).b
    );

    // 5. Full-surface undulating wet normal so studio light rolls over the moving liquid.
    vec2 surfaceRipple = vec2(
        cos(warpedP.x * 4.2 + t * 1.8),
        sin(warpedP.y * 4.2 - t * 1.6)
    ) * (0.08 + 0.18 * uEnergy) * depth;
    vec2 nXY = grad * domeSlope * 1.25 + surfaceRipple;
    vec3 n = normalize(vec3(nXY, sqrt(max(0.08, 1.0 - min(0.92, dot(nXY, nXY))))));

    vec3 lightDir = normalize(vec3(-0.45 - uTiltX * 0.25, -0.58 - uTiltY * 0.25, 0.68));
    vec3 viewDir = vec3(0.0, 0.0, 1.0);
    vec3 halfVec = normalize(lightDir + viewDir);

    float ndotl = dot(n, lightDir);
    float spec = pow(max(0.0, dot(n, halfVec)), 32.0) * (0.28 + 0.22 * uTreble);
    float fresnel = pow(1.0 - max(0.0, n.z), 2.4);
    float crispRim = smoothstep(-0.022, -0.002, d) * liqMask;

    col *= 0.94 + 0.14 * clamp(ndotl, 0.0, 1.0);
    col += vec3(1.0) * spec;
    col += mix(uFg.rgb, uAccent.rgb, 0.25) * (fresnel * 0.26 + crispRim * (0.24 + 0.20 * uBeat));

    fragColor = vec4(col * liqMask, liqMask) * qt_Opacity;
}
