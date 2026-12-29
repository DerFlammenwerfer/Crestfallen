/* World save v2: serialize the live world to a TGM map file,
which becomes the runtime map loaded at next boot. This replaced
the v1 savefile world save after benchmarking (Dun World init
182.647s vs 1367.67s with the v1 overlay); v1 was removed and
the helpers it shared with this serializer (skip list, per-type
vars, map z-levels, world name) now live at the end of this file.
Implemented with AI architecting.

Format: TGM as read by code/modules/mapping/reader.dm. Header
comment, then key definitions (objects first, turf, area last),
then one grid block per column per z-level, lines north to south.
Identical turf stacks are deduplicated into a single key. Live
save under data/persistence/maps/ with the base map file name;
timestamped backups (last 5) under backups/. Main-map z-levels
only, renumbered from z1.

Scope decisions:
- Mobs are not written (player characters have character saves;
  NPCs reset each round). This also covers client mobs and
  /mob/dead by construction.
- /obj/effect is skipped as transient, plus the skip list
  (loot spawners, landmarks, gate blockers).
- Only top-level objects on a turf are written. TGM has no
  contents nesting, so container contents are a known limitation
  of this prototype, not silently flattened onto the turf.
- Object vars: a conservative allowlist (name, desc, dir,
  icon_state, pixel_x, pixel_y, layer, density, opacity, color,
  alpha, anchored) written only when they differ from the type
  default, plus the per-type vars (persistence_world_type_vars)
  so doors, gates, beds, tents and the like keep their state.
  Values that cannot round-trip as TGM constants (atom/datum/
  client references) are dropped, never written raw.
- Turf vars are not written in this prototype; turf type and
  area type only. Openspace baseturfs therefore reload as the
  type default.

The walk is chunked with stoplag() so a full-map export during a
live round spreads across ticks instead of hitching. Triggered by
the "Export World TGM" admin verb below.

Benchmark instrumentation (removable): the export verb reports
elapsed seconds and output size to the invoking admin, labelled
BENCHMARK.

This code has not been compiled: BYOND cannot run on the
authoring machine. Compile locally before trusting it.
Implemented with AI architecting. */

GLOBAL_VAR_INIT(persistence_tgm_export_running, FALSE)

// BENCHMARK (removable): byte size of a file, or -1 if missing.
// Same pattern as chronicle_download_for_admin in economic_panel.dm.
/proc/persistence_benchmark_file_size(path)
	if(!fexists(path))
		return -1
	return length(file2text(file(path)))

// Generic object vars written when they differ from initial().
GLOBAL_LIST_INIT(persistence_tgm_generic_vars, list(
	"name", "desc", "dir", "icon_state", "pixel_x", "pixel_y",
	"layer", "density", "opacity", "color", "alpha", "anchored",
))

// Whether an object is written to the TGM export at all.
/proc/persistence_tgm_should_write(obj/O)
	if(istype(O, /obj/effect))
		return FALSE
	return persistence_world_should_save_atom(O)

/* Format one var value as a TGM constant, or return null when the
value cannot round-trip (references, images, datums). Strings are
escaped for the map parser; lists are rebuilt element by element
and dropped whole if any element cannot round-trip, so a partial
list never silently changes meaning. */
/proc/persistence_tgm_format_value(value)
	if(isnum(value))
		return "[value]"
	if(istext(value))
		var/escaped = replacetext(value, "\\", "\\\\")
		escaped = replacetext(escaped, "\"", "\\\"")
		escaped = replacetext(escaped, "\n", "\\n")
		return "\"[escaped]\""
	if(ispath(value))
		return "[value]"
	if(islist(value))
		var/list/L = value
		var/list/parts = list()
		for(var/entry in L)
			var/formatted = persistence_tgm_format_value(entry)
			if(isnull(formatted))
				return null
			var/assoc = L[entry]
			if(!isnull(assoc))
				var/formatted_assoc = persistence_tgm_format_value(assoc)
				if(isnull(formatted_assoc))
					return null
				parts += "[formatted] = [formatted_assoc]"
			else
				parts += formatted
		return "list([jointext(parts, ", ")])"
	return null

/* The var-edit block for one object, or "" when nothing differs
from the type defaults. Generic vars are compared against
initial(); per-type vars are written as they stand,
because a door's locked state matters even when it
is the default. */
/proc/persistence_tgm_var_edits(obj/O)
	var/list/edits = list()
	for(var/varname in GLOB.persistence_tgm_generic_vars)
		if(!(varname in O.vars))
			continue
		var/value = O.vars[varname]
		if(value == initial(O.vars[varname]))
			continue
		var/formatted = persistence_tgm_format_value(value)
		if(isnull(formatted))
			continue
		edits[varname] = formatted
	var/list/type_vars = persistence_world_type_vars(O)
	if(length(type_vars))
		for(var/varname in type_vars)
			if(!(varname in O.vars))
				continue
			var/formatted = persistence_tgm_format_value(O.vars[varname])
			if(isnull(formatted))
				continue
			edits[varname] = formatted
	/*
	Gates are marked restored in the export so their Initialize
	respects the saved open/closed state on map load: preopen
	gates would otherwise auto-open, bars auto-close, and gate
	blockers would stay dense regardless of saved density. The
	reader applies var edits before Initialize, so the flag is
	set in time. Implemented with AI architecting.
	*/
	if(istype(O, /obj/structure/gate))
		edits["persistence_restored"] = "1"
	if(!length(edits))
		return ""
	var/list/lines = list()
	var/index = 0
	for(var/varname in edits)
		index++
		var/suffix = index < length(edits) ? ";" : ""
		lines += "\t[varname] = [edits[varname]][suffix]"
	return "{\n[jointext(lines, "\n")]\n\t}"

/* One key definition body: objects (with var edits), then the
turf, then the area last, per the TGM spec in reader.dm. The
returned text is also the dedupe identity for the stack. */
/proc/persistence_tgm_stack_text(turf/T)
	var/list/parts = list()
	for(var/obj/O in T.contents)
		/*
		Multi-tile bound objects appear in the contents of every
		turf they cover, not only their loc. Writing them on each
		covered turf duplicates them on load (winch gates,
		bound_width 96, tripled). Only write an object on its
		actual loc turf. Implemented with AI architecting.
		*/
		if(O.loc != T)
			continue
		if(!persistence_tgm_should_write(O))
			continue
		parts += "[O.type][persistence_tgm_var_edits(O)]"
	parts += "[T.type]"
	var/area/A = T.loc
	parts += "[A.type]"
	return jointext(parts, ",\n")

/* Fixed-width key names: aaa, aab, ... padded with leading a's.
Width is chosen after the walk from the total key count, because
reader.dm requires every key in a map to have the SAME length and
crashes ("Inconsistent key length in DMM") otherwise - variable
spreadsheet-style names (a..z, aa..) would load-crash on any map
with more than 26 unique turf stacks. Lowercase only; reader
accepts [A-z]+ keys. */
/proc/persistence_tgm_key_name(index, width)
	var/name = ""
	var/n = index
	for(var/i in 1 to width)
		name = ascii2text(97 + (n % 26)) + name
		n = (n - (n % 26)) / 26
	return name

// Smallest width whose lowercase keys cover count distinct stacks.
/proc/persistence_tgm_key_width(count)
	var/width = 1
	var/capacity = 26
	while(capacity < count)
		width++
		capacity *= 26
	return width

/* Main-map z-levels only: station_start..station_end as recorded by
SSmapping when the main map loaded, excluding CentCom below and
other_z / transit / reserved levels above. Falls back to the map
z list if station_end was not recorded. Implemented with AI
architecting. */
/proc/persistence_v2_main_zs()
	var/start = SSmapping?.station_start
	var/end = SSmapping?.station_end
	if(!start || !end || end < start)
		return persistence_world_map_zs()
	var/list/zs = list()
	for(var/z in start to end)
		zs += z
	return zs

/* Export the live main map (or a bounded region, for testing) to a
TGM file at output_path. Z-levels are renumbered from z1 in the file
(live z2-z8 becomes file z1-z7) so it loads as a standalone main map
and displays in StrongDMM. Returns the output path, or null on
failure. Chunked with stoplag() every few thousand turfs; a watchdog
ceiling aborts a hung export so round-end reboot is never held
hostage. Implemented with AI architecting. */
#define PERSISTENCE_V2_SAVE_WATCHDOG (10 MINUTES)
/proc/persistence_export_world_tgm(output_path, x1 = 1, y1 = 1, x2 = 0, y2 = 0, list/zs = null)
	if(GLOB.persistence_tgm_export_running)
		return null
	GLOB.persistence_tgm_export_running = TRUE
	if(!x2)
		x2 = world.maxx
	if(!y2)
		y2 = world.maxy
	if(!length(zs))
		zs = persistence_v2_main_zs()
	if(!length(zs))
		log_world("Persistence: TGM export failed - no map z-levels found.")
		GLOB.persistence_tgm_export_running = FALSE
		return null
	var/start = world.realtime
	var/list/index_by_stack = list()
	var/list/key_bodies = list()
	// Columns hold stack indices during the walk; key names are
	// assigned afterwards, once the total count fixes their width.
	var/list/columns = list()
	var/turf_count = 0
	for(var/z in zs)
		for(var/x in x1 to x2)
			var/list/column = list()
			for(var/y in y2 to y1 step -1)
				var/turf/T = locate(x, y, z)
				var/stack = persistence_tgm_stack_text(T)
				var/index = index_by_stack[stack]
				if(!index)
					key_bodies += stack
					index = length(key_bodies)
					index_by_stack[stack] = index
				column += index
				turf_count++
				if(turf_count % 5000 == 0)
					stoplag()
					if(world.realtime - start > PERSISTENCE_V2_SAVE_WATCHDOG)
						log_world("Persistence: TGM export aborted by watchdog after [round((world.realtime - start) / 10, 0.1)]s.")
						GLOB.persistence_tgm_export_running = FALSE
						return null
			columns += list(list(x, zs.Find(z), column))
	var/width = persistence_tgm_key_width(length(key_bodies))
	var/list/grid_blocks = list()
	for(var/list/entry in columns)
		var/list/column = entry[3]
		var/list/named = list()
		for(var/index in column)
			named += persistence_tgm_key_name(index - 1, width)
		grid_blocks += "([entry[1]],1,[entry[2]]) = {\"\n[jointext(named, "\n")]\n\"}"
	var/list/out = list()
	out += "//MAP CONVERTED BY dmm2tgm.py THIS HEADER COMMENT PREVENTS RECONVERSION, DO NOT REMOVE"
	out += "// World save v2 export of [persistence_world_name()], [time2text(world.realtime, "YYYY-MM-DD hh:mm:ss")]. Implemented with AI architecting."
	for(var/i in 1 to length(key_bodies))
		out += "\"[persistence_tgm_key_name(i - 1, width)]\" = (\n[key_bodies[i]])"
	out += ""
	out += jointext(grid_blocks, "\n\n")
	var/path = output_path
	// rustg_file_write, not text2file: in this codebase text2file is
	// redefined to rustg_file_append, which would append a second
	// export onto the same file instead of replacing it.
	rustg_file_write(jointext(out, "\n"), path)
	GLOB.persistence_tgm_export_running = FALSE
	var/duration = round((world.realtime - start) / 10, 0.1)
	log_world("Persistence: TGM export complete: [turf_count] turfs, [length(key_bodies)] keys, [length(zs)] z-levels, [path], in [duration]s.")
	return path

/*
Runtime-copy lifecycle. The live save keeps the base map file name
under data/persistence/maps/; timestamped backups (last 5) live in
backups/. First boot seeds the runtime copy from the repo map;
thereafter the server loads the runtime copy only. Saves write a
temp file, verify it, back up the current live file, prune, then
replace the live file. No .dm file is needed beside the runtime
copy: that file only defines FORCE_MAP at compile time; loading is
by path through SSmapping. Implemented with AI architecting.
*/
/proc/persistence_v2_base_map_file()
	var/map_file = SSmapping?.config?.map_file
	if(islist(map_file))
		return length(map_file) ? map_file[1] : null
	return map_file

/proc/persistence_v2_repo_map_path()
	var/base_file = persistence_v2_base_map_file()
	if(!base_file || !SSmapping?.config?.map_path)
		return null
	return "_maps/[SSmapping.config.map_path]/[base_file]"

/proc/persistence_v2_live_path()
	var/base_file = persistence_v2_base_map_file()
	if(!base_file)
		return null
	return "data/persistence/maps/[base_file]"

/proc/persistence_v2_backup_dir()
	return "data/persistence/maps/backups/"

// Sanity check a candidate map file: exists, non-trivial size, TGM
// header and a z1 grid block present.
/proc/persistence_v2_map_sane(path)
	if(!path || !fexists(path))
		return FALSE
	var/text = file2text(file(path))
	if(length(text) < 1000)
		return FALSE
	if(!findtext(text, "MAP CONVERTED BY dmm2tgm.py"))
		return FALSE
	if(!findtext(text, "(1,1,1)"))
		return FALSE
	return TRUE

/*
Called by SSmapping loadWorld() before the main map loads. Returns
the runtime copy path to load, seeding it from the repo map on first
boot, or null to load the repo map (missing/corrupt runtime copy,
logged loudly). Implemented with AI architecting.
*/
/proc/persistence_v2_prepare_runtime_map()
	var/live_path = persistence_v2_live_path()
	var/repo_path = persistence_v2_repo_map_path()
	if(!live_path || !repo_path)
		log_world("Persistence: ERROR - world-save-v2 could not resolve map paths; loading repo map.")
		return null
	if(fexists(live_path))
		if(persistence_v2_map_sane(live_path))
			log_world("Persistence: loading world-save-v2 runtime map [live_path].")
			return live_path
		log_world("Persistence: ERROR - world-save-v2 runtime map [live_path] failed sanity checks; loading repo map [repo_path] instead. Restore a backup from [persistence_v2_backup_dir()] by hand if needed.")
		return null
	if(!fexists(repo_path))
		log_world("Persistence: ERROR - repo map [repo_path] not found; cannot seed world-save-v2 runtime map.")
		return null
	rustg_file_write(file2text(file(repo_path)), live_path)
	if(persistence_v2_map_sane(live_path))
		log_world("Persistence: seeded world-save-v2 runtime map [live_path] from [repo_path].")
		return live_path
	log_world("Persistence: ERROR - seeding world-save-v2 runtime map [live_path] failed; loading repo map.")
	return null

// Keep only the newest 5 backups for the current base map.
/proc/persistence_v2_prune_backups()
	var/base_file = persistence_v2_base_map_file()
	if(!base_file)
		return
	var/prefix = copytext(base_file, 1, length(base_file) - 3)
	var/list/backups = list()
	for(var/name in flist(persistence_v2_backup_dir()))
		if(findtext(name, prefix) == 1 && copytext(name, length(name) - 3) == ".dmm")
			backups += name
	backups = sortList(backups, GLOBAL_PROC_REF(cmp_text_dsc))
	if(length(backups) <= 5)
		return
	for(var/i in 6 to length(backups))
		fdel("[persistence_v2_backup_dir()][backups[i]]")

/*
Save the live world through the runtime-copy lifecycle: export to a
temp file, verify, back up current live (timestamped, last 5), then
replace live. Returns live path or null. Player messaging is the
caller's job. Implemented with AI architecting.
*/
/proc/persistence_v2_save_world()
	var/live_path = persistence_v2_live_path()
	if(!live_path)
		log_world("Persistence: world-save-v2 save failed - no live path.")
		return null
	var/temp_path = "[live_path].tmp"
	fdel(temp_path)
	if(!persistence_export_world_tgm(temp_path))
		fdel(temp_path)
		return null
	if(!persistence_v2_map_sane(temp_path))
		log_world("Persistence: ERROR - world-save-v2 temp save [temp_path] failed sanity checks; live map untouched.")
		fdel(temp_path)
		return null
	if(fexists(live_path))
		var/base_file = persistence_v2_base_map_file()
		var/prefix = copytext(base_file, 1, length(base_file) - 3)
		var/backup_path = "[persistence_v2_backup_dir()][prefix]-[time2text(world.realtime, "YYYYMMDD-hhmmss")].dmm"
		rustg_file_write(file2text(file(live_path)), backup_path)
		persistence_v2_prune_backups()
	rustg_file_write(file2text(file(temp_path)), live_path)
	fdel(temp_path)
	if(!persistence_v2_map_sane(live_path))
		log_world("Persistence: ERROR - world-save-v2 live map [live_path] failed sanity checks after save.")
		return null
	log_world("Persistence: world-save-v2 saved to [live_path].")
	return live_path

/client/proc/cmd_admin_export_world_tgm()
	set category = "Server"
	set name = "Export World TGM"
	set desc = "Save the live world to the world-save-v2 runtime map (data/persistence/maps/)."

	if(!check_rights(R_ADMIN))
		return
	if(GLOB.persistence_tgm_export_running)
		to_chat(usr, span_warning("A TGM export is already running."))
		return
	if(alert(usr, "Save the whole live world to the runtime map? Players get a 10 second warning first. The walk is chunked across ticks, but a full map still takes a while.", "Export World TGM", "Export", "Cancel") != "Export")
		return
	SSblackbox.record_feedback("tally", "admin_verb", 1, "Export World TGM")
	to_world(span_boldannounce("The world will be saved in 10 seconds."))
	sleep(10 SECONDS)
	to_world(span_boldannounce("Saving the world..."))
	var/bench_start = world.timeofday
	var/path = persistence_v2_save_world()
	if(path)
		to_world(span_boldannounce("World save complete."))
	else
		to_world(span_boldannounce("World save failed. The previous saved world is untouched."))
	var/bench_seconds = round((world.timeofday - bench_start) / 10, 0.1)
	if(path)
		var/bench_size = persistence_benchmark_file_size(path)
		to_chat(usr, span_notice("BENCHMARK world-save-v2: [bench_seconds]s elapsed, [bench_size] bytes, [path] (turf/key counts in world log)"))
		to_chat(usr, span_notice("TGM export complete: [path]"))
		message_admins("Admin [key_name_admin(usr)] exported the world to TGM: [path]")
		log_admin("[key_name(usr)] exported the world to TGM: [path]")
	else
		to_chat(usr, span_warning("TGM export failed. See the world log."))

/*
Shared world-save helpers, moved here from the retired v1 world
save (world_save.dm) when v1 was removed. The skip list, per-type
vars, world name, map z-levels, and should-save check are the
parts the TGM serializer uses. Implemented with AI architecting.
*/

// Atom types never saved (and never recreated). Loot spawners fire at
// round start, so saving them would double-spawn loot; landmarks and
// mapping helpers self-delete after loading. A gate's blockers are
// derived state — the gate rebuilds them in its Initialize — so
// saving them would duplicate them on load, and an orphan blocker
// stays dense forever, blocking the gate's turfs even when it is open.
GLOBAL_LIST_INIT(persistence_world_skip_types, list(
	/obj/effect/spawner/lootdrop,
	/obj/effect/landmark,
	/obj/gblock,
))

/* Per-type extra vars, by typepath. A mineral door's open/closed and
locked state live in its own vars, not in density, so they are
saved explicitly — as are its lock id and hash, which are plain
values (not references) and are what a key matches against. More
types gain entries here as they need them. The list is built up
instead of returning early, so a type can carry both the general
entries (a structure's redstone id) and its own (a gate's gid).
Ids are only added when set, so structures without one do not bloat
the save with a null entry. Implemented with AI architecting. */
/proc/persistence_world_type_vars(obj/O)
	var/list/vars = list()
	// A structure's redstone id is the plain-string link between a
	// trigger (lever, pressure plate) and a reaction (grille,
	// passage, shutter). The attached-object references do not
	// survive a savefile, so the id is saved and the link rebuilt
	// after the load (see persistence_relink_redstone).
	if(istype(O, /obj/structure) && O.vars["redstone_id"])
		vars += list("redstone_id")
	if(istype(O, /obj/structure/mineral_door))
		vars += list("door_opened", "locked", "lockid", "lockhash", "grant_resident_key")
	// A key lying in the world (in a chest, on a table) keeps its
	// lock id and hash the same way a carried one does.
	if(istype(O, /obj/item/roguekey))
		vars += list("lockid", "lockhash")
	// Tent kits and their components. The kit's assembled state, its
	// stable id, its repair debts, and its roof's turf coordinates
	// (as "x,y,z" strings) are saved, so a load can re-link the kit
	// to the walls, doors, and roof it placed. A component saves the
	// owning kit's id (the reference itself does not survive a
	// savefile) and its integrity, so a damaged wall stays damaged.
	if(istype(O, /obj/item/tent_kit))
		vars += list("assembled", "tent_id", "repair_debt_cloth", "repair_debt_silk", "parts_destroyed_count", "roof_turf_coords", "roof_tile_coords")
	if(istype(O, /obj/structure/tent_component))
		vars += list("parent_tent_id", "obj_integrity")
	// Beds: who claimed this bed as their home. A bed is a world
	// atom, so without this the claim would reset on every restart
	// and the character's saved home would point at a bed that no
	// longer knows them. tavern_property is a type default, not
	// instance state, so it needs no entry here.
	if(istype(O, /obj/structure/bed))
		vars += list("claimed_by")
	// A floor grille's open/closed state (togg) and whether it is
	// broken. Without these an open grille comes back closed, and a
	// broken one comes back whole enough to be a platform again —
	// the icon alone (a generic var) shows the state but does not
	// restore the platform flags behind it.
	if(istype(O, /obj/structure/bars/grille))
		vars += list("togg", "obj_broken")
	// A floor hatch's open/closed state (togg) and whether it is
	// broken — same pattern as a grille. Without these an open
	// hatch comes back looking open but behaving closed, and a
	// broken one comes back a platform again.
	if(istype(O, /obj/structure/floordoor))
		vars += list("togg", "obj_broken")
	// A lever's pulled/unpulled state. Its icon is a generic var,
	// but the var behind it decides what the next pull does.
	if(istype(O, /obj/structure/lever))
		vars += list("toggled")
	// A gate's and a winch's gid is the plain-string link between
	// them (the attached_gate/attached_to references do not survive
	// a savefile). Without it every winch matches the first gate
	// after a load, because a missing gid is null on both sides.
	if(istype(O, /obj/structure/gate) && O.vars["gid"])
		vars += list("gid")
	if(istype(O, /obj/structure/winch) && O.vars["gid"])
		vars += list("gid")
	if(!length(vars))
		return null
	return vars


// a-z0-9, like the character-save sanitiser). Falls back to "world"
// if the map config is not loaded yet. (The global config datum has
// no map_name — it lives on the map config, SSmapping.config.)
/proc/persistence_world_name()
	var/name = SSmapping?.config?.map_name || "world"
	var/sanitized = ""
	for(var/i in 1 to length(name))
		var/ch = copytext(name, i, i + 1)
		if(ch >= "a" && ch <= "z")
			sanitized += ch
		else if(ch >= "A" && ch <= "Z")
			sanitized += lowertext(ch)
		else if(ch >= "0" && ch <= "9")
			sanitized += ch
	if(!length(sanitized))
		sanitized = "world"
	if(length(sanitized) > 64)
		sanitized = copytext(sanitized, 1, 65)
	return sanitized

// Root and per-map save directories.

// it is the last z overall, so it is cut off here. CentCom (z 1,
// compiled in) is below station_start and is not a map z-level.
// Runtime turf-reservation levels are also excluded: they are marked
// with the ZTRAIT_RESERVED trait and are runtime scratch space, not
// persistent world state, so they are never saved. Away-mission levels
// are excluded the same way: zones loaded as new z-levels (for example
// through /datum/map_template/load_new_z()) are marked with the
// ZTRAIT_AWAY trait, and they are transient exploration or mining
// zones, not persistent world state. Implemented with AI architecting.
/proc/persistence_world_map_zs()
	var/start = SSmapping?.station_start || 1
	var/end = world.maxz
	var/transit_z = SSmapping?.transit?.z_value
	if(transit_z && transit_z <= end)
		end = transit_z - 1
	var/list/zs = list()
	for(var/z in start to end)
		if(SSmapping?.level_trait(z, ZTRAIT_RESERVED))
			continue
		if(SSmapping?.level_trait(z, ZTRAIT_AWAY))
			continue
		zs += z
	return zs

// The map-default turf types, captured at boot right after the map
// loads and before the world save is overlaid (see SSmapping).
// Keyed by a numeric turf key (x + y*1000 + z*1000000). The diff
// save compares each turf's current type against this baseline and
// only writes turfs that changed. Season-changed turfs are excluded
// separately (see persistence_is_season_change). Implemented with AI
// architecting.

// mapping helpers are never saved.
/proc/persistence_world_should_save_atom(obj/O)
	for(var/skip_type in GLOB.persistence_world_skip_types)
		if(istype(O, skip_type))
			return FALSE
	return TRUE

// Save one atom (and its contents, recursively) as a positional list:
