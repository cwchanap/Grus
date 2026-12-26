shader_type spatial;
render_mode unshaded, depth_draw_never, blend_mix, shadows_disabled;

uniform vec4 fog_color : source_color;
uniform sampler2D darkness : filter_linear, repeat_disable;

void fragment() {
	vec2 tex_size = vec2(textureSize(darkness, 0));
	// Corner samples sit on the centres of their texels, not the UV edges.
	vec2 uv = (UV * (tex_size - 1.0) + 0.5) / tex_size;
	ALBEDO = fog_color.rgb;
	ALPHA = texture(darkness, uv).r;
}
