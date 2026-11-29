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

void main() {
    float scale = max(0.001, 0.5 - uPad);
    vec2 p = (qt_TexCoord0 - 0.5) / scale;
    float px = 2.0 / max(uCoverSize, 1.0);

    float r = length(p);
    float aa = px * 0.9;

    // Larger spinning vinyl disc filling the cover span cleanly, with subtle bass pulse.
    float discR = 0.985 + 0.022 * uBass + 0.015 * uBeat;

    // Tight, clean audio-reactive perimeter aura that smoothly fades inside the bleed zone.
    float angle = atan(p.y, p.x);
    float s = sin(uSpin);
    float c = cos(uSpin);
    vec2 rotDir = vec2(c * p.x + s * p.y, -s * p.x + c * p.y);
    vec2 edgeUV = clamp(normalize(rotDir + 1e-5) * 0.44 + 0.5, 0.02, 0.98);
    vec3 edgeTint = texture(source, edgeUV).rgb;
    float lumEdge = dot(edgeTint, vec3(0.299, 0.587, 0.114));
    vec3 vividTint = clamp(mix(vec3(lumEdge), edgeTint, 1.40) * 1.15 + 0.04, 0.0, 1.0);

    float glowSpread = 0.028 + 0.040 * uBass + 0.024 * uBeat;
    float glowBand = exp(-pow(max(0.0, r - discR) / glowSpread, 2.0));
    // Fade gracefully before the outer bleed boundary so it never hits a hard edge.
    float edgeFade = 1.0 - smoothstep(1.12, 1.28, r);
    float glowA = glowBand * edgeFade * clamp(0.08 + 0.34 * uBass + 0.24 * uBeat, 0.0, 0.62)
        * smoothstep(discR - 0.018, discR + 0.004, r);
    vec3 glowCol = mix(vividTint, uAccent.rgb, 0.20);
    vec4 outPremul = vec4(glowCol * glowA, glowA);

    // Subtle grounded circular shadow hugging the disc edge.
    float rShadow = length(p - vec2(0.0, 0.020));
    float shadowA = (1.0 - smoothstep(discR - 0.04, discR + 0.055, rShadow)) * 0.26 * edgeFade;
    outPremul = outPremul + vec4(0.0, 0.0, 0.0, shadowA) * (1.0 - outPremul.a);

    // Main circular disc mask with crisp hollow center spindle hole.
    float holeR = 0.046;
    float outerMask = 1.0 - smoothstep(discR - aa, discR + aa, r);
    float holeMask  = smoothstep(holeR - aa, holeR + aa, r);
    float discMask  = outerMask * holeMask;

    if (discMask > 0.001) {
        vec2 rotP = vec2(c * p.x + s * p.y, -s * p.x + c * p.y);
        vec2 artUV = clamp((rotP / discR) * 0.5 + 0.5, 0.0, 1.0);
        vec3 col = texture(source, artUV).rgb;

        // Etched concentric micro-grooves on the outer vinyl zone.
        float grooveZone = smoothstep(0.62, 0.74, r);
        float microGroove = 0.5 + 0.5 * sin(r * 280.0 + sin(angle * 2.0 + uSpin) * 0.25);
        float macroGroove = 0.5 + 0.5 * sin(r * 78.0);
        float trackGap = exp(-pow((r - 0.80) * 100.0, 2.0)) + exp(-pow((r - 0.91) * 115.0, 2.0));
        col *= mix(1.0, 0.77 + 0.13 * microGroove + 0.05 * macroGroove, grooveZone);
        col *= (1.0 - 0.28 * trackGap);

        // Subtle groove luminance wave pulsing with mid/treble.
        float groovePulse = exp(-pow((r - (0.72 + 0.18 * uMid)) * 18.0, 2.0)) * uTreble * 0.14 * grooveZone;
        col += glowCol * groovePulse;

        // Crisp center label groove ring around r = 0.28.
        float labelRing = exp(-pow((r - 0.28) * 125.0, 2.0));
        col *= (1.0 - 0.26 * labelRing);
        float labelBevel = exp(-pow((r - 0.273) * 165.0, 2.0));
        col += vec3(1.0) * labelBevel * (0.12 + 0.14 * uBeat);

        // Satin metallic spindle collar (r: 0.046..0.098).
        float collar = 1.0 - smoothstep(0.090, 0.100, r);
        vec3 collarCol = mix(vec3(0.06), uFg.rgb * 0.18, 0.5 + 0.5 * sin(angle * 2.0 - 0.8));
        col = mix(col, collarCol, collar * 0.88);
        float spindleRim = exp(-pow((r - holeR - 0.006) * 180.0, 2.0));
        col += uFg.rgb * spindleRim * (0.32 + 0.20 * uBeat);

        // Restrained stationary dual-lobe anisotropic vinyl sheen.
        float lightAngle = -0.68 + uTiltX * 0.35 + uTiltY * 0.2;
        float diffA = angle - lightAngle;
        float lobe1 = pow(abs(cos(diffA)), 10.0);
        float lobe2 = pow(abs(cos(diffA + 0.22)), 26.0);
        float radialFade = smoothstep(0.12, 0.30, r) * (1.0 - smoothstep(discR - 0.03, discR, r));
        float sheenStrength = (0.09 + 0.09 * grooveZone + 0.10 * uTreble + 0.07 * uBeat) * radialFade;
        col += vec3(1.0) * (lobe1 * 0.70 + lobe2 * 0.50) * sheenStrength;

        // Outer beveled glass-vinyl rim catch light.
        float outerRim = smoothstep(discR - px * 2.6, discR - px * 0.4, r) * outerMask;
        float rimShine = clamp(0.16 + 0.32 * uBass + 0.22 * uBeat + 0.12 * max(0.0, cos(angle + 0.85)), 0.0, 0.82);
        col = mix(col, mix(uFg.rgb, glowCol, 0.45), outerRim * rimShine);

        vec4 discPremul = vec4(col * discMask, discMask);
        outPremul = discPremul + outPremul * (1.0 - discMask);
    }

    fragColor = outPremul * qt_Opacity;
}
