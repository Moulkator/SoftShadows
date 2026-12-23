shader_type canvas_item;
render_mode unshaded, BLEND;
// Blurs the hard shape of a wall or Path shadow, from the bench to its tiles in a page.
// The pixels around count like the height of half a ball: that turns a straight edge
// into exactly the fade that Soft Shadows uses (smoothstep).
uniform sampler2D ov_bench;
uniform vec4 ov_channel : hint_color;
uniform float ov_radius = 0.0;         // of the blur, in pixels of the bench
uniform float ov_peak = 1.0;
uniform bool ov_invert = false;        // the bench holds one minus the shape (copy_shape.gd)

// UV: pixel of the shape in the bench. COLOR: pixel of the limits in the bench, colour
// channel of the shape, colour channel of the limits (negative if there are none).
// If the softness changes along the line, the limits are two pictures side by side, and
// four times the distance between them is added to the channel of the shape. Softness =
// the second one divided by the first one.
varying vec2 ov_limits;
varying flat vec3 ov_places;

float ov_pick(vec3 c, float place) {
	return place < 0.5 ? c.r : (place < 1.5 ? c.g : c.b);
}

float ov_limit(ivec2 spot) {
	return ov_pick(texelFetch(ov_bench, spot, 0).rgb, ov_places.y);
}

void vertex() {
	ov_limits = COLOR.rg;
	float second = floor(COLOR.b * 0.25);
	ov_places = vec3(COLOR.b - second * 4.0, COLOR.a, second);
}

void fragment() {
	float radius = ov_radius;
	if (ov_places.y > -0.5) {
		ivec2 spot = ivec2(ov_limits);
		if (ov_limit(spot) < 0.002) {
			// Outside, unless it is a gap of one pixel between two parts.
			ivec2 side = ivec2(1, 0);
			if (min(ov_limit(spot + side.xy), ov_limit(spot - side.xy)) < 0.002) side = ivec2(0, 1);
			if (min(ov_limit(spot + side.xy), ov_limit(spot - side.xy)) < 0.002) discard;
			spot += side;
		}
		if (ov_places.z > 0.5) radius *= clamp(ov_limit(spot + ivec2(int(ov_places.z + 0.5), 0)) / ov_limit(spot), 0.0, 1.0);
	}
	vec2 pixel = 1.0 / vec2(textureSize(ov_bench, 0));
	float sum = 0.0;
	float weights = 0.0;
	int far = int(radius);
	float limit = max(radius * radius, 0.01);
	for (int y = -far; y <= far; y++) {
		for (int x = -far; x <= far; x++) {
			vec2 d = vec2(float(x), float(y));
			float weight = 1.0 - dot(d, d) / limit;
			if (weight > 0.0) {
				weight = sqrt(weight);
				sum += weight * ov_pick(textureLod(ov_bench, (UV + d) * pixel, 0.0).rgb, ov_places.x);
				weights += weight;
			}
		}
	}
	float shape = sum / weights;
	COLOR = vec4(ov_channel.rgb * ov_peak * (ov_invert ? 1.0 - shape : shape), 1.0);
}
