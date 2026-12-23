// The darkest alpha of each shadow, one pixel per shadow. This file only holds the
// end of the shader: ShadowMerge.gd puts it after the shared part of merged.shader.

varying vec2 ov_spot;

void vertex() {
	ov_spot = VERTEX;
}

void fragment() {
	int id = int(ov_spot.y) * 64 + int(ov_spot.x);
	float best = 0.0;
	// Points spread evenly, never in line with a straight shadow (Fibonacci lattice).
	for (int i = 0; i < 17711; i++) {
		int k = i * 10946;
		k -= (k / 17711) * 17711;
		best = max(best, ov_alpha_in(id, (vec2(float(i), float(k)) + 0.5) / 17711.0 - 0.5));
	}
	COLOR = vec4(best, best, best, 1.0);
}
