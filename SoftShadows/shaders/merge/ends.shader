// For each end of a line that is cut straight: the other shadow that goes on past it, all along it,
// if there is one. The two then blend there (merged.shader). Two pixels per end: the strongest of
// the shadows drawn above that line, then of those drawn below. Red and green: its id. Blue: how
// dark it is at least at both corners of the cut. Found here once for the whole end: every pixel
// next to it gets the same answer, and many lines that end side by side stay fast.
// This file only holds the end of the shader: ShadowMerge.gd puts it after the shared part of
// merged.shader.

varying vec2 ov_spot;
varying flat float ov_owner;

void vertex() {
	ov_spot = VERTEX;
	ov_owner = UV.x;
}

void fragment() {
	int id = int(ov_owner + 0.5);
	ivec2 spot = ivec2(ov_spot) - ivec2(64, 0);
	bool wanted = spot.x - (spot.x / 2) * 2 == 1;
	vec4 end = texelFetch(ov_lists, ivec2(spot.x / 2, spot.y), 0);
	vec2 way = ov_unpack(end.z);
	vec2 side = vec2(-way.y, way.x) * end.w * 0.7;
	float level = texelFetch(ov_rows, ivec2(5, id), 0).w;
	float blur = 1.0 / texelFetch(ov_rows, ivec2(7, id), 0).z;
	ivec2 list = ov_list(end.xy, level);
	float best = 0.0;
	int who = 0;
	bool below = false;
	for (int i = 0; i < list.y; i++) {
		int p = list.x + i / 4;
		vec4 four = texelFetch(ov_lists, ivec2(p - (p / 256) * 256, p / 256), 0);
		int k = i - (i / 4) * 4;
		float code = k == 0 ? four.x : (k == 1 ? four.y : (k == 2 ? four.z : four.w));
		int other = int(code - step(65536.0, code) * 65536.0 + 0.5);
		if (other == id) {
			below = true;
			continue;
		}
		if (below != wanted || texelFetch(ov_rows, ivec2(5, other), 0).w != level) continue;
		float least = min(ov_alpha(other, end.xy + side), ov_alpha(other, end.xy - side));
		// Drawn below, it shows the shadow of the line a little further. Not if it gets much paler
		// there: that would go over its other edge.
		if (below) least = min(least, ov_alpha(other, end.xy + way * blur) * 1.5);
		if (least > best) {
			best = least;
			who = other;
		}
	}
	COLOR = vec4(float(who - (who / 128) * 128) / 127.0, float(who / 128) / 127.0, best, 1.0);
}
