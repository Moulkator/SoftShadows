shader_type canvas_item;
// Draws a shadow that overlaps others: only the part that the shadows drawn above
// it do not already draw. See lib/merge/ShadowMerge.gd.

// One row per shadow:
// 0: centre on the map, reach (squared), opacity
// 1: map offset from the centre -> position in the shadow's box (-0.5 to 0.5)
// 2: picture of its shape: centre and size in the page
// 3: picture of its object: centre and size in the page. For a wall or a Path: start and
//    number of its ends that are cut straight, in the "lists" image
// 4: position in the shadow's box -> position in the object's picture
// 5: step used to measure the direction, places of its pictures, level
// 6: node -> map, axes
// 7: node -> map, origin; sharpness (1 / blur radius on the map)
// 8: picture of what the walls let through: centre and size in the page
// The shadow of a wall or a Path can be cut in tiles. Then places is 65536 and
// 2: columns, rows, start of its tiles in the "lists" image
uniform sampler2D ov_rows;
// Four ids per pixel: for each map cell, the shadows that touch it, top one first. 65536
// more near an end that is cut straight, and in the cells just past that end.
// Or one pixel per tile: corner and size in the page, place (negative if empty).
// Or one pixel per end that is cut straight: its middle, way out of the line, half width.
uniform sampler2D ov_lists;
// One pixel per shadow, 64 per line: its darkest alpha (peak.shader). To the right of them, two
// pixels per end that is cut straight, placed as in the "lists" image: the shadow that goes on
// past that end (ends.shader).
uniform sampler2D ov_peaks;
// Start and length of the list of each map cell. 512 x 512 cells, then again from 0.
uniform sampler2D ov_cells;
uniform sampler2D ov_page0;
uniform sampler2D ov_page1;
uniform sampler2D ov_page2;
uniform sampler2D ov_page3;

// place = page * 3 + colour channel
float ov_read(int place, vec2 uv) {
	int page = place / 3;
	int channel = place - page * 3;
	vec3 c;
	if (page == 0) c = textureLod(ov_page0, uv, 0.0).rgb;
	else if (page == 1) c = textureLod(ov_page1, uv, 0.0).rgb;
	else if (page == 2) c = textureLod(ov_page2, uv, 0.0).rgb;
	else c = textureLod(ov_page3, uv, 0.0).rgb;
	return channel == 0 ? c.r : (channel == 1 ? c.g : c.b);
}

// The tile at a position in the box of a wall or Path shadow: position in the page,
// size of the tile in the page, place.
vec4 ov_tile(int id, vec2 at) {
	vec4 box = texelFetch(ov_rows, ivec2(2, id), 0);
	vec2 p = clamp((at + 0.5) * box.xy, vec2(0.0), box.xy - 0.0001);
	vec2 corner = floor(p);
	int k = int(box.z + corner.y * box.x + corner.x + 0.5);
	vec4 tile = texelFetch(ov_lists, ivec2(k - (k / 256) * 256, k / 256), 0);
	return vec4(tile.xy + tile.z * (p - corner), tile.zw);
}

// Alpha of a shadow at a position in its box, without its opacity.
float ov_alpha_in(int id, vec2 at) {
	int places = int(texelFetch(ov_rows, ivec2(5, id), 0).z + 0.5);
	if (places >= 65536) {
		vec4 tile = ov_tile(id, at);
		return tile.w < 0.0 ? 0.0 : ov_read(int(tile.w + 0.5), tile.xy);
	}
	vec4 spot = texelFetch(ov_rows, ivec2(2, id), 0);
	float a = ov_read(places - (places / 16) * 16, spot.xy + spot.zw * at);
	if (a <= 0.0) return 0.0;
	// The hole under the object.
	int cut = places / 16 - (places / 256) * 16;
	if (cut < 15) {
		vec4 fit = texelFetch(ov_rows, ivec2(4, id), 0);
		vec2 p = at * fit.xy + fit.zw;
		if (max(abs(p.x), abs(p.y)) < 0.5) {
			spot = texelFetch(ov_rows, ivec2(3, id), 0);
			a *= 1.0 - ov_read(cut, spot.xy + spot.zw * p);
		}
	}
	if (places >= 256) {
		spot = texelFetch(ov_rows, ivec2(8, id), 0);
		a *= ov_read(places / 256 - 1, spot.xy + spot.zw * at);
	}
	return a;
}

// Alpha of a shadow at a map position.
float ov_alpha(int id, vec2 map) {
	vec4 circle = texelFetch(ov_rows, ivec2(0, id), 0);
	vec2 d = map - circle.xy;
	if (dot(d, d) > circle.z) return 0.0;
	vec4 m = texelFetch(ov_rows, ivec2(1, id), 0);
	vec2 at = m.xy * d.x + m.zw * d.y;
	if (max(abs(at.x), abs(at.y)) > 0.5) return 0.0;
	return ov_alpha_in(id, at) * circle.w;
}

// Start and length of the list of the map cell at a position. Each level has its own cells.
ivec2 ov_list(vec2 map, float level) {
	vec2 cell = floor(map / 128.0) + vec2(97.0, 181.0) * level;
	cell -= floor(cell / 512.0) * 512.0;
	return ivec2(texelFetch(ov_cells, ivec2(cell), 0).rg + 0.5);
}

vec2 ov_unpack(float p) {
	float x = floor(p / 4096.0);
	return (vec2(x, p - x * 4096.0) - 2048.0) / 2047.0;
}

// ======== END OF THE PART SHARED WITH peak.shader AND ends.shader ========

uniform float ov_id = 0.0;
uniform vec2 ov_grow = vec2(1.0);
uniform vec2 ov_shift = vec2(0.0);
uniform vec4 ov_color = vec4(0.0, 0.0, 0.0, 1.0);

varying flat vec4 ov_axes;
varying flat vec2 ov_origin;

void vertex() {
	int id = int(ov_id + 0.5);
	VERTEX = VERTEX * ov_grow + ov_shift;
	// Map position of a pixel, from the pixel itself: the corners of each shadow
	// are snapped to the screen pixels, so they cannot be trusted for this.
	vec4 axes = texelFetch(ov_rows, ivec2(6, id), 0);
	mat4 full = WORLD_MATRIX * EXTRA_MATRIX;
	mat2 to_map = mat2(axes.xy, axes.zw) * inverse(mat2(full[0].xy, full[1].xy));
	vec2 unit = vec2(1.0 / PROJECTION_MATRIX[0][0], 1.0 / PROJECTION_MATRIX[1][1]);
	vec2 corner = -PROJECTION_MATRIX[3].xy * unit - full[3].xy;
	ov_axes = vec4(to_map[0] * unit.x, to_map[1] * unit.y);
	ov_origin = texelFetch(ov_rows, ivec2(7, id), 0).xy + to_map * corner;
}

// Direction in which a shadow gets darker, on the map. Then how its slope changes along
// each axis: between two ends of a line that face each other, only that tells its shape.
// Next to an end that is cut straight ("near" from 0 to 1), what is past the cut would tell the
// wrong direction: it is only read across the line, and not on the cut itself.
vec4 ov_slope(int id, vec2 map, float alpha, vec4 end, float near) {
	vec4 circle = texelFetch(ov_rows, ivec2(0, id), 0);
	vec4 m = texelFetch(ov_rows, ivec2(1, id), 0);
	vec4 info = texelFetch(ov_rows, ivec2(5, id), 0);
	vec2 d = map - circle.xy;
	vec2 at = m.xy * d.x + m.zw * d.y;
	vec4 spot = texelFetch(ov_rows, ivec2(2, id), 0);
	int places = int(info.z + 0.5);
	vec2 uv;
	vec2 s;
	int place;
	if (places >= 65536) {
		vec4 tile = ov_tile(id, at);
		uv = tile.xy;
		s = spot.xy * tile.z * info.xy;
		place = int(tile.w + 0.5);
	} else {
		uv = spot.xy + spot.zw * at;
		s = spot.zw * info.xy;
		place = places - (places / 16) * 16;
	}
	vec2 after = vec2(ov_read(place, uv + vec2(s.x, 0.0)), ov_read(place, uv + vec2(0.0, s.y)));
	vec2 before = vec2(ov_read(place, uv - vec2(s.x, 0.0)), ov_read(place, uv - vec2(0.0, s.y)));
	vec2 slope = (after - before) / info.xy * circle.w;
	vec2 bend = places >= 65536 ? ((after + before) * circle.w - 2.0 * alpha) / info.xy : vec2(0.0);
	vec4 dir = vec4(slope.x * m.x + slope.y * m.y, slope.x * m.z + slope.y * m.w, bend.x * abs(m.x) + bend.y * abs(m.y), bend.x * abs(m.z) + bend.y * abs(m.w));
	if (near > 0.0) {
		vec2 side = vec2(-end.y, end.x);
		float size = info.x / length(m.xz);
		s *= size / info.xy;
		uv -= s * (m.xy * end.x + m.zw * end.y) * max(1.5 - end.z / size, 0.0);
		s *= m.xy * side.x + m.zw * side.y;
		float high = ov_read(place, uv + s);
		float low = ov_read(place, uv - s);
		vec4 across = vec4(side * (high - low), vec2(0.0));
		if (places >= 65536) across.zw = side * side * (high + low - 2.0 * ov_read(place, uv));
		dir = mix(dir, across * circle.w / size, near);
	}
	return dir;
}

// The darkest alpha of a shadow, rounded up: what is left of the number can hold something else.
float ov_tone(int id, float alpha) {
	ivec2 spot = ivec2(id - (id / 64) * 64, id / 64);
	return ceil(max(texelFetch(ov_peaks, spot, 0).r * texelFetch(ov_rows, ivec2(0, id), 0).w, alpha) * 16384.0) / 16384.0;
}

float ov_only_tone(float t) {
	return floor(t * 16384.0) / 16384.0;
}

// Two numbers from -1 to 1 in one. ov_unpack gives them back.
float ov_pack(vec2 v) {
	vec2 n = floor(clamp(v, -1.0, 1.0) * 2047.0 + 2048.5);
	return n.x * 4096.0 + n.y;
}

// Around the place where a line is cut straight, at its end, what is read next to a point can
// be past the cut. How far from it, in blur radii.
float ov_blind(float sharp) {
	return max(0.2, 2.5 * sharp);
}

// The nearest end of a line that is cut straight: way out of the line, distance to the cut on
// the map, then how much it counts here, from 0 to 1. "which": its place in the "lists" image.
vec4 ov_end(int id, vec2 map, float sharp, out int which) {
	vec4 list = texelFetch(ov_rows, ivec2(3, id), 0);
	int first = int(list.x + 0.5);
	int last = first + int(list.y + 0.5);
	vec4 best = vec4(0.0);
	which = first;
	for (int k = first; k < last; k++) {
		vec4 end = texelFetch(ov_lists, ivec2(k - (k / 256) * 256, k / 256), 0);
		vec2 way = ov_unpack(end.z);
		vec2 d = end.xy - map;
		float far = dot(d, way);
		if (far * sharp < -max(ov_blind(sharp), 1.0) || far * sharp > 1.6) continue;
		float near = (1.0 - smoothstep(0.0, far < 0.0 ? 1.0 : 1.6, abs(far) * sharp)) * (1.0 - smoothstep(0.9, 1.1, abs(d.x * way.y - d.y * way.x) / end.w));
		if (near > best.w) {
			best = vec4(way, far, near);
			which = k;
		}
	}
	return best;
}

// Does a shadow that has such an end too go on past this one? 0 if it stops at the same place.
float ov_goes_on(vec4 end, vec4 other_end, float sharp) {
	if (other_end.w <= 0.0) return 1.0;
	float same = dot(end.xy, other_end.xy);
	return smoothstep(0.5, 1.5, (other_end.z - max(end.z, 0.0) * same) / max(ov_blind(sharp) / sharp * same, 1.0));
}

// How dark another shadow is just past such an end, from what it is here: a blurred edge goes
// from 0 to 1 like an S.
float ov_past(vec4 end, float other, vec2 dir) {
	float more = 0.5 * dot(dir, end.xy) * max(end.z, 0.0) / max(other * (1.0 - other), 0.001);
	return other / (other + (1.0 - other) * exp(-clamp(more, -20.0, 20.0)));
}

// The shadow that goes on past such an end (k: its place in the "lists" image), all along it: its
// id, then from 0 to 1 how much the two blend there, from how dark it is next to the line that stops.
// "below": 0 for the shadows drawn above that line, 1 for those drawn below.
vec2 ov_cover(int k, int below, float tone) {
	vec3 c = texelFetch(ov_peaks, ivec2(64 + (k - (k / 256) * 256) * 2 + below, k / 256), 0).rgb;
	return vec2(floor(c.r * 127.0 + 0.5) + floor(c.g * 127.0 + 0.5) * 128.0, smoothstep(0.42, 0.6, c.b / tone));
}

// The union stops with a step at such an end. How much to hide it: not where the other shadow
// is too pale for that, nor where it is at its darkest, which hides the end by itself.
float ov_hide(float weight, float there) {
	float full = there * there;
	full *= full;
	return weight * smoothstep(0.15, 0.6, there) * (1.0 - full * full);
}

// Union of two blurred edges: coverage in x, sharpness in y, and their directions.
// What they have in common follows Frank's formula (a copula), set by the angle
// between them: nothing if they face each other, a * b if they cross at a right
// angle, the smaller of the two if they run along each other. Where the slope is
// much weaker than on a straight edge, as between two shadows, the direction
// means nothing and the angle fades to a right angle.
// hide: next to a cut end, more and more as if they ran along each other: the darker one
// counts. Not between lines that face each other, that would open a pale gap there.
// touch: for two ends that touch, each one gives its part of the pixels in between.
vec4 ov_join(vec4 a, vec2 b, vec4 dir_b, float hide, float touch) {
	if (a.x <= 0.0 || b.x >= 0.999) return vec4(b, ov_pack(dir_b.xy / (b.y * 4.0)), ov_pack(dir_b.zw / (b.y * 4.0)));
	if (a.x >= 0.999) return a;
	vec4 dir_a = vec4(ov_unpack(a.z), ov_unpack(a.w)) * a.y * 4.0;
	float slope_a = max(length(dir_a), 2.7 * a.y * a.x * (1.0 - a.x) + 0.000001);
	float slope_b = max(length(dir_b), 2.7 * b.y * b.x * (1.0 - b.x) + 0.000001);
	float q = asin(clamp(dot(dir_a, dir_b) / (slope_a * slope_b), -1.0, 1.0)) * 0.63662;
	q = mix(q, 0.95, hide * clamp(1.0 + q, 0.0, 1.0));
	q = mix(q, -1.0, touch);
	float t = clamp(abs(q) * (8.0 - 2.45 * q * q) / max(1.0 - q * q, 0.0001), 0.05, 80.0);
	float y = q < 0.0 ? 1.0 - b.x : b.x;
	float lo = min(a.x, y);
	float hi = max(a.x, y);
	float near = exp(-t * (hi - lo));
	float part = 1.0 + near - exp(-t * hi) - exp(-t * (1.0 - lo));
	float common = lo - log(part / (1.0 - exp(-t))) / t;
	float da = (a.x < y ? 1.0 : near) * (1.0 - exp(-t * y)) / part;
	float dy = (a.x < y ? near : 1.0) * (1.0 - exp(-t * a.x)) / part;
	float sharp = (a.y * a.x + b.y * b.x) / (a.x + b.x);
	vec4 dir = (dir_a * (q < 0.0 ? da : 1.0 - da) + dir_b * (1.0 - dy)) / (sharp * 4.0);
	return vec4(clamp(q < 0.0 ? b.x + common : a.x + b.x - common, 0.0, 1.0), sharp, ov_pack(dir.xy), ov_pack(dir.zw));
}

void fragment() {
	int id = int(ov_id + 0.5);
	vec2 ndc = FRAGCOORD.xy * SCREEN_PIXEL_SIZE * 2.0 - 1.0;
	vec2 map = ov_axes.xy * ndc.x + ov_axes.zw * ndc.y + ov_origin;
	float own = ov_alpha(id, map);
	if (own <= 0.0) discard;
	float own_tone = ov_tone(id, own);

	// The shadows that touch this map cell. Each level has its own cells.
	float level = texelFetch(ov_rows, ivec2(5, id), 0).w;
	ivec2 list = ov_list(map, level);
	int start = list.x;
	int count = list.y;

	// Its own place in the list. Looked for first: with one loop for both, graphics
	// drivers make a shader that is twice as slow.
	vec4 four = vec4(0.0);
	int before = 0;
	float own_id = ov_id;
	for (int i = 0; i < count; i += 4) {
		int p = start + i / 4;
		four = texelFetch(ov_lists, ivec2(p - (p / 256) * 256, p / 256), 0);
		vec4 ids = four - step(65536.0, four) * 65536.0;
		if (ids.x == ov_id) { before = i; own_id = four.x; break; }
		if (ids.y == ov_id) { before = i + 1; own_id = four.y; break; }
		if (ids.z == ov_id) { before = i + 2; own_id = four.z; break; }
		if (ids.w == ov_id) { before = i + 3; own_id = four.w; break; }
	}
	count = before;

	// One layer per tone, the darkest first: the union of the shadows that are at
	// least that dark. So a pale shadow never darkens a dark one. Not more than 6: with 8, the
	// whole shader is up to twice as slow. With more tones than that in one place, the palest
	// ones share the last layer.
	vec4 layer[6];
	float tones[6];
	int layers = 0;
	float above = 0.0;
	float all = 0.0;
	// The nearest cut end of the shadows so far, and the first layer that has that shadow. Then
	// the union of the shadows that stop there, and its tone. How dark each layer is past that
	// end, these shadows not counted, is added to its tone (see ov_tone): two more arrays would
	// make the whole shader slower, even where nothing ends.
	vec4 cut = vec4(0.0);
	int cut_from = 6;
	vec4 stop = vec4(0.0);
	float stop_tone = 0.0;
	// Past the cut end of a line drawn above, its shadow goes on a little, fading out, but only in
	// a shadow drawn below that goes on past that end: how dark here, its tone, the id of that other
	// shadow, how much the two blend.
	vec4 trail = vec4(0.0, 1.0, 0.0, 0.0);
	// From the top shadow down to this one: every shadow then gets the same sums.
	for (int i = 0; i <= count; i++) {
		int who = id;
		float code = own_id;
		float a = own;
		float tone = own_tone;
		if (i < count) {
			int k = i - (i / 4) * 4;
			if (k == 0) {
				int p = start + i / 4;
				four = texelFetch(ov_lists, ivec2(p - (p / 256) * 256, p / 256), 0);
			}
			code = k == 0 ? four.x : (k == 1 ? four.y : (k == 2 ? four.z : four.w));
			who = int(code - step(65536.0, code) * 65536.0 + 0.5);
			a = ov_alpha(who, map);
			if ((a <= 0.0 && code < 65536.0) || texelFetch(ov_rows, ivec2(5, who), 0).w != level) continue;
			tone = ov_tone(who, a);
		} else {
			if (layers == 0 && trail.x <= 0.0) break;
			above = all;
		}
		float sharp = texelFetch(ov_rows, ivec2(7, who), 0).z;
		vec4 end = vec4(0.0);
		float near = 0.0;
		vec4 later = trail;
		int which = 0;
		if (code >= 65536.0) {
			end = ov_end(who, map, sharp, which);
			// Two pixels of its picture, on the map: from there to the cut, it can be paler.
			float edge = 2.0 * texelFetch(ov_rows, ivec2(5, who), 0).x / length(texelFetch(ov_rows, ivec2(1, who), 0).xz);
			if (i < count && end.w > 0.0 && end.z < edge) {
				vec2 cover = ov_cover(which, 1, tone);
				if (cover.y > 0.0) {
					float its = ov_alpha(who, map + end.xy * (end.z - edge)) * end.w;
					if (its > trail.x) later = vec4(its, tone, cover);
				}
			}
			if (a <= 0.0) {
				trail = later;
				continue;
			}
		}
		float whole = a;
		if (end.w > 0.0) {
			if (end.z * sharp < -ov_blind(sharp)) end = vec4(0.0);
			else near = 1.0 - smoothstep(1.0, 2.0, end.z * sharp / ov_blind(sharp));
			end.w *= smoothstep(0.0, 0.04, a / tone);
		}
		if (end.w * all > 0.0) {
			// Drawn below a shadow that goes on past its end: the closer to its end, the nearer to
			// that one ("there": how dark it is on the cut).
			vec2 cover = ov_cover(which, 0, tone);
			if (cover.y > 0.0) {
				float there = ov_alpha(int(cover.x), map + end.xy * end.z);
				// Only where that shadow is: the next map cell may not have it in its list.
				a -= max(a - there, 0.0) * end.w * cover.y * smoothstep(0.0, 1.0, all / max(there, 0.001));
			}
		}
		// How much of the trail it holds.
		float held = trail.x > 0.0 && int(trail.z) == who ? trail.w * smoothstep(0.0, 0.5, whole / trail.y) : 0.0;
		if (i == count && layers == 0) {
			// Nothing above it here, but maybe that trail.
			own += max(trail.x - own, 0.0) * held;
			break;
		}
		vec4 dir = whole / tone < 0.999 ? ov_slope(who, map, whole, end, near) / tone : vec4(0.0);
		int at = 0;
		while (at < layers && tones[at] > tone + 0.002) at++;
		float share = 1.0;
		if (at == 6) {
			// No layer left: it goes in the last one, for its share of that tone.
			at = 5;
			share = tone / ov_only_tone(tones[5]);
		} else if (at == layers || tones[at] < tone - 0.002) {
			vec4 last = layer[5];
			float last_tone = layers == 6 ? ov_only_tone(tones[5]) : 0.0;
			if (layers < 6) layers++;
			for (int j = layers - 1; j > at; j--) {
				layer[j] = layer[j - 1];
				tones[j] = tones[j - 1];
			}
			layer[at] = at > 0 ? layer[at - 1] : vec4(0.0);
			tones[at] = tone;
			if (cut.w > 0.0) {
				float over = at > 0 ? ov_only_tone(tones[at - 1]) : 0.0;
				if (at > 0) tones[at] += tones[at - 1] - over;
				if (at <= cut_from) cut_from += cut_from < 5 ? 1 : 0;
				else {
					// See below: near a cut end, the pale layers are filled first.
					float low = at + 1 < layers ? ov_only_tone(tones[at + 1]) : 0.0;
					float deep = layer[at].x * (over - low);
					layer[at - 1].x = mix(layer[at - 1].x, max(deep - tone + low, 0.0) / (over - tone), cut.w);
					layer[at].x = mix(layer[at].x, min(deep / (tone - low), 1.0), cut.w);
				}
			}
			if (last_tone > 0.0) {
				// No layer left: the two last ones become one, as dark as they were together.
				layer[5] = vec4(mix(layer[5].x, last.x, last_tone / ov_only_tone(tones[5])), last.yzw);
			}
		}
		// Two cut ends. Does each shadow go on past the end of the other one, and do the ends
		// touch? Do the lines stop at the same place, side by side?
		vec3 meet = vec3(1.0, 1.0, 0.0);
		float same = 0.0;
		if (cut.w * end.w > 0.0) {
			float turn = dot(cut.xy, end.xy);
			meet = vec3(ov_goes_on(cut, end, sharp), ov_goes_on(end, cut, sharp), smoothstep(0.0, 0.4, -turn) * (1.0 - smoothstep(0.5, 1.5, abs(cut.z + end.z))));
			same = (1.0 - meet.x) * smoothstep(0.9, 0.99, turn);
		}
		if (end.w > cut.w || same > 0.0) {
			// Lines that stop at the same place: their usual union, without what hides their ends.
			float part = a / tone;
			if (same > 0.0) part *= same;
			else {
				stop = vec4(0.0);
				stop_tone = tone;
			}
			float dark = tone > stop_tone ? part : stop.x;
			float pale_tone = min(tone, stop_tone);
			stop = ov_join(stop, vec2(part, sharp), dir, 0.0, 0.0);
			stop_tone = max(tone, stop_tone);
			stop.x = mix(dark, stop.x, pale_tone / stop_tone);
		}
		float sum = 0.0;
		for (int j = 0; j < layers; j++) {
			float high = ov_only_tone(tones[j]);
			float low = j + 1 < layers ? ov_only_tone(tones[j + 1]) : 0.0;
			if (j >= at) {
				vec2 part = vec2(a / tone, sharp);
				vec4 way = dir;
				float hide = 0.0;
				float touch = 0.0;
				if (cut.w + end.w > 0.0) {
					bool with = j >= cut_from;
					float past = (tones[j] - high) * 18000.0;
					float there = 0.0;
					if (end.w > 0.0) {
						// Near its end, it fills the pale layers first: where another shadow is
						// as dark as this one there, no step is left.
						float size = max(high - low, 0.001);
						part.x = mix(part.x, clamp((a - low) / size, 0.0, 1.0), end.w);
						way *= mix(1.0, a > low && a < high ? tone / size : 0.0, end.w);
					}
					if (with) {
						there = ov_past(cut, part.x, way.xy) * meet.x;
						hide = ov_hide(cut.w, there);
						touch = meet.z;
					}
					if (end.w > 0.0) {
						float here = ov_past(end, layer[j].x, ov_unpack(layer[j].z) * layer[j].y * 4.0);
						if (with) here = max(here * meet.y, past);
						hide = max(hide, ov_hide(end.w, here));
						if (!with || end.w > cut.w) past = here;
					}
					tones[j] = high + max(past, there) / 18000.0;
				}
				vec4 joined = ov_join(layer[j], part, way, hide, touch);
				layer[j] = vec4(mix(layer[j].x, joined.x, share), joined.yzw);
			}
			sum += (high - low) * layer[j].x;
			// Already as dark as this shadow can get: nothing left to draw.
			if (i < count && high > own_tone - 0.002 && layer[j].x > 0.998) discard;
		}
		// Never paler than without this shadow, nor than the lines that stop here by themselves.
		all = max(all, max(sum, stop.x * stop_tone));
		all += max(trail.x - all, 0.0) * held;
		trail = later;
		if (end.w > cut.w) {
			cut = end;
			cut_from = at;
		}
	}
	if (layers > 0) {
		own = (all - above) / max(1.0 - above, 0.001);
		if (own <= 0.0) discard;
	}
	COLOR = vec4(ov_color.rgb, own / max(texelFetch(ov_rows, ivec2(0, id), 0).w, 0.001));
}
