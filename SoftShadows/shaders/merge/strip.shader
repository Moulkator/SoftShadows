shader_type canvas_item;
render_mode unshaded, BLEND;
// Draws a part of a wall or Path shadow in one colour channel: on the bench (shape and
// limits), then in a page (ends). See scripts/strip_shape.gd.
// BLEND becomes blend_add or blend_sub. Added, parts that overlap stay at 1. First
// subtracted, then added: the stronger one stays.
uniform vec4 ov_channel : hint_color;
// 0: the hard shape. 1: all that it covers. 2 and 3: how close to the middle, then the
// same multiplied by the softness. 4: an end, with its fade.
uniform int ov_use = 0;

void vertex() {
	// Dungeondraft moves each point to the nearest whole pixel: here is what that changes
	// in red. UV is how much red changes per unit.
	mat4 full = WORLD_MATRIX * EXTRA_MATRIX;
	vec2 spot = (full * vec4(VERTEX, 0.0, 1.0)).xy;
	COLOR.r += dot((floor(spot + 0.5) - spot) / full[0].x, UV);
}

void fragment() {
	float across = COLOR.r / max(COLOR.b, 0.00001);
	float far = abs(across);
	float pixel = max(fwidth(across), 0.00001);
	float value = 1.0;
	if (ov_use == 0) {
		value = clamp((1.0 - far) / pixel + 0.5, 0.0, 1.0) * COLOR.g;
	} else if (ov_use == 4) {
		float fade = clamp((far - COLOR.g) / max(1.0 - COLOR.g, pixel), 0.0, 1.0);
		value = COLOR.a * (1.0 - fade * fade * (3.0 - 2.0 * fade));
	} else if (ov_use > 1) {
		value = max(0.26 - 0.25 * far, 0.01) * (ov_use == 3 ? COLOR.g : 1.0);
	}
	COLOR = vec4(ov_channel.rgb * value, 1.0);
}
