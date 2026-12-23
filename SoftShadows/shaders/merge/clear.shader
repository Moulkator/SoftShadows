shader_type canvas_item;
render_mode unshaded, blend_mul;
// Empties one colour channel of a page.
uniform vec4 ov_channel : hint_color;

void fragment() {
	COLOR = vec4(1.0 - ov_channel.rgb, 1.0);
}
