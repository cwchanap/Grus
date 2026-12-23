shader_type canvas_item;

// The result screens' CSS-style colour grade over the key art.

uniform float grayscale = 0.0;
uniform float saturation = 1.0;
uniform float brightness = 1.0;
uniform float sepia = 0.0;

void fragment() {
	vec3 rgb = texture(TEXTURE, UV).rgb;
	float luma = dot(rgb, vec3(0.2126, 0.7152, 0.0722));
	rgb = mix(vec3(luma), rgb, saturation * (1.0 - grayscale)) * brightness;
	vec3 warm = vec3(
		dot(rgb, vec3(0.393, 0.769, 0.189)),
		dot(rgb, vec3(0.349, 0.686, 0.168)),
		dot(rgb, vec3(0.272, 0.534, 0.131)));
	COLOR = vec4(mix(rgb, warm, sepia), 1.0);
}
