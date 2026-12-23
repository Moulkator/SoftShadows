shader_type canvas_item;
render_mode unshaded, blend_add;
// Fills one colour channel of a picture.
uniform vec4 ov_channel : hint_color;

void fragment() {
	COLOR = vec4(ov_channel.rgb, 1.0);
}
