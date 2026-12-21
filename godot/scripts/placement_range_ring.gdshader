// Dashed ground ring for the placement ghost: a soft circle near the quad
// edge with evenly spaced dashes around it. Presentation only.
shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, blend_mix, shadows_disabled;

uniform vec4 ring_color : source_color = vec4(0.95, 0.93, 0.78, 0.85);
uniform float radius = 0.94;
uniform float thickness = 0.035;
uniform float dashes = 28.0;

void fragment() {
	vec2 p = UV * 2.0 - 1.0;
	float d = length(p);
	float edge = max(fwidth(d), 0.002);
	float band = 1.0 - smoothstep(thickness - edge, thickness + edge, abs(d - radius));
	float angle = atan(p.y, p.x) / 6.2831853;
	float dash = step(0.5, fract(angle * dashes));
	ALBEDO = ring_color.rgb;
	ALPHA = ring_color.a * band * dash;
}
