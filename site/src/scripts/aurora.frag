#version 300 es
precision highp float;
in vec2 uv;
out vec4 color;
uniform float seconds;

// Smooth, spatially coherent variation along each curtain.
float grain(float x) {
    vec2 p = floor(x) + vec2(0., 1.);
    vec2 n = fract(sin(mod(p, 4096.) * 12.9898) * 43758.5453);
    return mix(n.x, n.y, smoothstep(0., 1., fract(x))) - .5;
}

float curtain(float x, float y, float layer) {
    float t = seconds * (.34 + layer * .065);
    float drift = x + .055 * sin(t + x * 3. + layer);
    float edge = .44 + .13 * sin(4. * drift + layer * .5)
                     + .12 * cos(2. * x + layer + .28 * sin(t))
                     + .03 * sin(9. * x + layer + t)
                     + .012 * sin(23. * x - 1.3 * t + layer);
    float h = y - edge;
    // Narrow luminous lower edge, longer and softer rays above it.
    float falloff = exp(-abs(h) * (h > 0. ? 30. : 7.));
    float strands = x * 330. + 3. * sin(5. * x + t) + h * 9. + layer * 97.;
    float rays = .26 * grain(strands) + .18 * grain(strands * .21 - t);
    return falloff * (.72 + .28 * sin(11. * x + layer - t) + rays);
}

void main() {
    vec2 p = vec2(uv.x * 1400. / 480., 1. - uv.y);
    vec3 sky = vec3(6,8,34) + p.y * p.y * vec3(75,42,120);
    sky += curtain(p.x, p.y, 0.) * vec3(30,230,151);
    sky += curtain(p.x, p.y, 1.) * vec3(12,80,119);
    sky += curtain(p.x, p.y, 2.) * vec3(115,40,152);
    color = vec4(sky / 255., 1.);
}
