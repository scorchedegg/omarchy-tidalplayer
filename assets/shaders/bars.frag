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

    // 22 clean floating vertical pill bars spanning the cover width with no box
    // and no ghost backdrop behind them. Uses exact analytical pixel width `px`
    // (no `fwidth` across cell boundaries) so zero stray lines ever appear.
    const float NUM_BARS = 22.0;
    float barPos = (p.x * 0.5 + 0.5) * NUM_BARS;
    float barIdx = floor(barPos);
    float cellX = fract(barPos) - 0.5;

    if (barIdx < 0.0 || barIdx > NUM_BARS - 1.0) {
        fragColor = vec4(0.0);
        return;
    }

    // Mirror frequency mapping from center outward: punchy bass in the middle,
    // vocals/mids flanking, crisp treble on the outer edges.
    float centerDist = abs((barIdx + 0.5) / NUM_BARS - 0.5) * 2.0;
    float amp = sampleSpectrum(pow(centerDist, 0.85));

    // Graceful tapered resting ribbon that can peak slightly beyond the nominal
    // top/bottom span into the bleed zone without hitting a square frame.
    float restHalf = mix(0.30, 0.12, centerDist * centerDist);
    float barHalfH = clamp(restHalf + amp * 0.78 + uBeat * 0.14 * (1.0 - centerDist * 0.5), 0.08, 1.12);

    float barHalfW = 0.36;
    vec2 cellScale = vec2(2.0 / NUM_BARS, 1.0);
    vec2 localP = vec2(cellX * cellScale.x, p.y);
    vec2 pillSize = vec2(barHalfW * cellScale.x, barHalfH);
    float pillR = pillSize.x * 0.92;
    float dBar = sdRoundBox(localP, pillSize, min(pillR, pillSize.y));

    float barAA = px * 0.95;
    float barMask = 1.0 - smoothstep(-barAA, barAA, dBar);

    if (barMask < 0.001) {
        fragColor = vec4(0.0);
        return;
    }

    // Sample full cover art cleanly inside each floating pill bar.
    vec2 artUV = clamp((p / 1.06) * 0.5 + 0.5, 0.0, 1.0);
    vec3 art = texture(source, artUV).rgb;

    // Subtle luminance lift and soft tip sheen on active bars.
    float tipProx = smoothstep(barHalfH - 0.14, barHalfH, abs(p.y));
    vec3 col = art * (1.0 + 0.12 * amp) + vec3(1.0) * (tipProx * amp * 0.12);

    fragColor = vec4(col * barMask, barMask) * qt_Opacity;
}
