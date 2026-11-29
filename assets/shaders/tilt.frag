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

void main() {
    float scale = max(0.001, 0.5 - uPad);
    vec2 p = (qt_TexCoord0 - 0.5) / scale;
    float px = 2.0 / max(uCoverSize, 1.0);

    // 3D perspective ray-plane intersection against a tilted sleeve plane.
    float maxAngle = 0.215;
    float ay = uTiltX * maxAngle;
    float ax = -uTiltY * maxAngle;

    float cy = cos(ay), sy = sin(ay);
    float cx = cos(ax), sx = sin(ax);

    vec3 rightAxis = vec3(cy, 0.0, -sy);
    vec3 downAxis  = vec3(sy * sx, cx, cy * sx);
    vec3 normal    = normalize(cross(rightAxis, downAxis));

    float camDist = 4.6;
    float lift = mix(0.0, -0.075, uHover);
    vec3 ro = vec3(0.0, 0.0, -camDist);
    vec3 rd = normalize(vec3(p, camDist));

    float denom = dot(rd, normal);
    float t = (dot(vec3(0.0, 0.0, lift) - ro, normal)) / (abs(denom) > 1e-4 ? denom : 1e-4);
    vec3 hit = ro + rd * t;
    vec3 rel = hit - vec3(0.0, 0.0, lift);
    vec2 planeP = vec2(dot(rel, rightAxis), dot(rel, downAxis));

    float d = sdRoundBox(planeP, vec2(1.0), uRadius);
    float aa = px * 0.9;
    float cardMask = 1.0 - smoothstep(-aa, aa, d);

    if (cardMask < 0.001) {
        fragColor = vec4(0.0);
        return;
    }

    vec2 artUV = clamp(planeP * 0.5 + 0.5, 0.0, 1.0);
    vec3 col = texture(source, artUV).rgb;

    // Soft, restrained studio satin lighting that gently follows the tilt.
    vec3 lightDir = normalize(vec3(-0.38 - uTiltX * 0.30, -0.46 - uTiltY * 0.30, -0.90));
    vec3 viewDir = normalize(-rd);
    vec3 halfVec = normalize(lightDir + viewDir);

    float ndotl = dot(-normal, lightDir);
    col *= 0.97 + 0.06 * clamp(ndotl, 0.0, 1.0);

    float sheenCoord = dot(planeP, normalize(vec2(0.75, 0.65))) + (uTiltX * 0.55 + uTiltY * 0.45);
    float broadSheen = exp(-pow(sheenCoord - 0.10, 2.0) * 3.0) * (0.012 + 0.048 * uHover);
    float spec = pow(clamp(dot(-normal, halfVec), 0.0, 1.0), 18.0) * (0.010 + 0.048 * uHover);
    col += vec3(1.0) * (broadSheen + spec);

    float rimWidth = px * 1.15;
    float rim = smoothstep(-rimWidth * 2.0, -rimWidth * 0.25, d) * cardMask;
    float edgeCatch = 0.13 + 0.11 * uHover * clamp(0.5 + 0.5 * dot(normalize(planeP + 1e-4), vec2(-uTiltX, -uTiltY)), 0.0, 1.0);
    col = mix(col, uFg.rgb, rim * edgeCatch);

    fragColor = vec4(col * cardMask, cardMask) * qt_Opacity;
}
