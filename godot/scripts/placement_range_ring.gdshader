// Dashed ground ring for the placement ghost: the catalogue range measured
// from the building footprint rectangle, matching combat acquisition. `p` is
// the fragment's centre-relative world position on the ground plane; outside
// the footprint its distance is the length to the nearest rectangle edge or
// corner. `thickness` is the half-width on either side of that centreline in
// world cells. Presentation only.
shader_type spatial;
render_mode unshaded, cull_disabled, depth_draw_never, blend_mix, shadows_disabled;

uniform vec4 ring_color : source_color = vec4(0.451, 0.898, 0.561, 0.9);
uniform vec2 footprint_half = vec2(1.0, 1.0);
uniform vec2 quad_half = vec2(9.06, 9.06);
uniform float range = 8.0;
uniform float thickness = 0.04;
uniform float dashes = 90.0;

void fragment() {
	vec2 p = (UV * 2.0 - 1.0) * quad_half;
	vec2 rectangle_delta = abs(p) - footprint_half;
	vec2 outside = max(rectangle_delta, vec2(0.0));
	float d = length(outside);
	float edge = max(fwidth(d), 0.002);
	float band = 1.0 - smoothstep(thickness - edge, thickness + edge, abs(d - range));
	float angle = atan(p.y, p.x) / 6.2831853;
	float dash = step(0.5, fract(angle * dashes));
	ALBEDO = ring_color.rgb;
	ALPHA = ring_color.a * band * dash;
}
