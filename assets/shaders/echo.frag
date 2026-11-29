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

float sdRoundBox(vec2 p, vec2 b, float r) {
    vec2 q = abs(p) - b + r;
    return min(max(q.x, q.y), 0.0) + length(max(q, 0.0)) - r;
}

vec4 sampleEchoShell(vec2 p, float layerIdx, float bandAmp, float px, float cornerR) {
    // Each echo expands outward into the bleed zone with live audio + beat punch,
    // and shifts in 3D parallax opposite the cursor tilt.
    float depth = layerIdx + 1.0; // 1..4
    float expand = 1.0 + depth * (0.018 + 0.056 * bandAmp + 0.024 * uBeat);
    vec2 parallax = vec2(-uTiltX, -uTiltY) * (depth * 0.028 * uHover);

    // Subtle alternating breath-rotation on loud hits for dimensional motion.
    float dirSign = mod(layerIdx, 2.0) < 0.5 ? 1.0 : -1.0;
    float rotA = dirSign * (bandAmp * 0.026 * sin(uTime * 1.3 + depth) + uBeat * 0.012);
    float s = sin(rotA);
    float c = cos(rotA);

    vec2 q = (p - parallax) / expand;
    vec2 rq = vec2(c * q.x - s * q.y, s * q.x + c * q.y);

    float d = sdRoundBox(rq, vec2(0.92), cornerR * 2.2);
    float aa = px * 1.1;
    float mask = 1.0 - smoothstep(-aa, aa, d);
    if (mask < 0.001) return vec4(0.0);

    // Delicate chromatic RGB split that grows on outer echo layers.
    vec2 uv = rq / 0.92 * 0.5 + 0.5;
    vec2 disp = normalize(rq + 1e-4) * (0.004 * depth * (0.5 + bandAmp));
    vec3 col = vec3(
        texture(source, clamp(uv + disp, 0.002, 0.998)).r,
        texture(source, clamp(uv,        0.002, 0.998)).g,
        texture(source, clamp(uv - disp, 0.002, 0.998)).b
    );

    // Luminous glass-prism edge outline on each echo shell.
    float edgeLine = smoothstep(-px * 2.6, -px * 0.3, d) * mask;
    float lum = dot(col, vec3(0.299, 0.587, 0.114));
    vec3 vivid = clamp(mix(vec3(lum), col, 1.45) * 1.18, 0.0, 1.0);
    col = mix(vivid, uFg.rgb, edgeLine * 0.38);

    // Outer layers fade softly both with depth and before the outer bleed edge.
    float bleedFade = 1.0 - smoothstep(1.14, 1.29, max(abs(p.x), abs(p.y)));
    float depthFade = (1.0 - layerIdx * 0.21);
    float audioVis = clamp(0.14 + 0.42 * bandAmp + 0.22 * uBeat, 0.0, 0.68);
    float alpha = mask * bleedFade * depthFade * audioVis;

    return vec4(col * alpha, alpha);
}

void main() {
    float scale = max(0.001, 0.5 - uPad);
    vec2 p = (qt_TexCoord0 - 0.5) / scale;
    float px = 2.0 / max(uCoverSize, 1.0);

    // Composite 4 expanding 3D audio-echo shells back-to-front.
    vec4 outPremul = vec4(0.0);

    vec4 e3 = sampleEchoShell(p, 3.0, uTreble * 0.7 + uEnergy * 0.3, px, uRadius);
    outPremul = e3 + outPremul * (1.0 - e3.a);

    vec4 e2 = sampleEchoShell(p, 2.0, uMid * 0.7 + uTreble * 0.3, px, uRadius);
    outPremul = e2 + outPremul * (1.0 - e2.a);

    vec4 e1 = sampleEchoShell(p, 1.0, uBass * 0.5 + uMid * 0.5, px, uRadius);
    outPremul = e1 + outPremul * (1.0 - e1.a);

    vec4 e0 = sampleEchoShell(p, 0.0, uBass, px, uRadius);
    outPremul = e0 + outPremul * (1.0 - e0.a);

    // Crisp foreground cover card: shifts slightly toward cursor (3D parallax)
    // and subtly punches forward on bass hits.
    vec2 frontShift = vec2(uTiltX, uTiltY) * (0.026 * uHover);
    float frontScale = 0.92 + 0.026 * uBass + 0.018 * uBeat;
    vec2 fp = (p - frontShift) / frontScale;

    float dFront = sdRoundBox(fp, vec2(1.0), uRadius * 1.4);
    float frontAA = px * 0.9;
    float frontMask = 1.0 - smoothstep(-frontAA, frontAA, dFront);

    if (frontMask > 0.001) {
        vec2 artUV = clamp(fp * 0.5 + 0.5, 0.0, 1.0);
        vec3 col = texture(source, artUV).rgb;

        // Subtle glass rim catch-light pulsing softly with the beat.
        float rim = smoothstep(-px * 2.2, -px * 0.3, dFront) * frontMask;
        col = mix(col, uFg.rgb, rim * (0.16 + 0.16 * uBeat));

        vec4 frontPremul = vec4(col * frontMask, frontMask);
        outPremul = frontPremul + outPremul * (1.0 - frontMask);
    }

    fragColor = outPremul * qt_Opacity;
}
