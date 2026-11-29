#!/usr/bin/env bash
#
# Everything, in the order that fails fastest.
#
# Each check answers a question none of the others can:
#
#   shaders       does the shader compile, through a real GLSL compiler,
#                 before a host has to find out. A shader that will not
#                 compile presents to an operator as "the mixer does
#                 nothing", with the real message buried in the log.
#   build         a fresh universal Release build, which is what ships
#   suites        the plugin's claims, measured: two inputs at two sizes
#                 with two MaxUVs, the key's delay behind the fill as a
#                 whole-pixel translation AND as partial coverage, the
#                 crawl against the closed form the clock error predicts,
#                 the roll and its wrap at TWO rasters, what the fader's
#                 Video position is actually worth, what Amiga Mode and
#                 Crawl Wrap scale and what they do not (at 640x360 and
#                 320x180, each with a negative control), that their
#                 defaults ARE the old behaviour, that a one-character
#                 mutation of the shipped GLSL fails a check, that a
#                 see-through layer keys its clear areas as video and an
#                 opaque one renders the old arithmetic, that every GL binding
#                 the plugin touches goes back as the host left it, and that
#                 the clock's unit is worked out in a host without a jump
#   repeat        Resolume draws each instant two or more times (output,
#                 preview, thumbnails) with the same SetTime: thirty frames
#                 drawn once and drawn three times must be the same bytes
#   sweep         does every control change the picture
#   registration  does the bundle contain a plugin at all -- a file-scope
#                 CFFGLPluginInfo nothing names, which a linker may drop
#                 while still producing a bundle that loads and exports
#                 plugMain
#   lipo          is the macOS build really universal, or did CMake latch
#                 the architecture list before -DCMAKE_OSX_ARCHITECTURES
#                 arrived and report success anyway
#   plist         does CFBundleExecutable name the binary that is actually
#                 on disk -- if it does not, codesign reports "code object
#                 is not signed at all" about a *nested* object and mentions
#                 neither the plist nor the cause
#   codesign      the exact command the release job runs, against a copy
#   oxbow         the name, id and TYPE a host sees. This one earns its
#                 place here more than anywhere else in the fleet: the
#                 only thing that makes this a mixer rather than an effect
#                 is the eighth argument of a macro, nothing in the build
#                 would notice if it were wrong, and a mixer that
#                 registered as an effect would be handed one input and
#                 return FF_FAIL for ever.
#   bench         the render cost, for the record. Not pass/fail -- there is
#                 no threshold worth asserting on somebody else's GPU -- but
#                 a verify run leaves a timing on the record, which is what
#                 turns "it feels slower" into a comparison.
#
# The last five are release-job work done locally on purpose. A check that
# only runs in CI, after a tag, is a check that will catch you after the tag.
#
set -uo pipefail

cd "$(dirname "$0")/.."

# oxbow, the FFGL test host. It sits beside this repo's checkout -- and from
# a git worktree `..` is the worktrees folder, not Projects/resolume, so the
# main checkout is found through git's common dir as well. OXBOW names the
# binary outright.
OXBOW_REPO=""
for candidate in "../oxbow" \
                 "$(dirname "$(git rev-parse --path-format=absolute --git-common-dir 2>/dev/null)")/../oxbow"; do
	if [ -d "$candidate/build" ]; then
		OXBOW_REPO="$candidate"
		break
	fi
done
OXBOW_REPO="${OXBOW_REPO:-../oxbow}"

BUILD="${BUILD:-build-universal}"
failures=0

# The harness and the sweep instantiate the real plugin, which logs. Keep
# their lines out of ~/Library/Logs/genlock, which is the log an Arena run is
# read from -- see "Reading the log after an Arena run" in AGENTS.md.
GENLOCK_LOG_DIR="${GENLOCK_LOG_DIR:-$( mktemp -d )/logs}"
export GENLOCK_LOG_DIR

step() { printf '\n\033[1m== %s\033[0m\n' "$1"; }
pass() { printf '   \033[32mok\033[0m   %s\n' "$1"; }
fail() { printf '   \033[31mFAIL\033[0m %s\n' "$1"; failures=$(( failures + 1 )); }

#---------------------------------------------------------------------------
# The shader, through a real GLSL compiler.
#
# --target-env=opengl4.5 with -fauto-map-locations: glslc targets SPIR-V,
# which demands an explicit layout( location ) on every uniform and varying.
# Those are Vulkan rules and not GLSL ones, and without the flag every shader
# "fails" for reasons that have nothing to do with the code.
#
# glslc is optional -- `brew install shaderc` -- so a machine without it skips
# rather than fails.
#---------------------------------------------------------------------------
shaders_compile() {
	local dir bad=0 n=0 shader

	if ! command -v glslc >/dev/null 2>&1; then
		printf '   skipped: glslc not installed (brew install shaderc)\n'
		return 0
	fi

	dir="$( mktemp -d )"

	python3 - "$dir" <<'SHADERS_PY'
import re, sys, pathlib
out = pathlib.Path( sys.argv[ 1 ] )

# Where this repo keeps its GLSL.
FILES = [
	"source/Shaders.cpp",
]

# A shader may be several adjacent raw strings (MSVC caps one literal at about
# 16 KB), so everything up to the terminating semicolon is joined. Nothing
# here is assembled at run time -- there is one pass -- but the joining stays,
# because the day a string grows past the cap is not the day to discover the
# extraction only ever read the first half of it.
named = {}
for f in FILES:
	text = pathlib.Path( f ).read_text()
	for m in re.finditer( r'(\w+)\s*=\s*((?:\s*(?://[^\n]*\n)*\s*R"\(.*?\)")+)\s*;', text, re.S ):
		named[ m.group( 1 ) ] = "".join( re.findall( r'R"\((.*?)\)"', m.group( 2 ), re.S ) )

for name, body in named.items():
	if not ( body.lstrip().startswith( "#version" ) and "void main" in body ):
		continue
	# The vertex shader is the one that writes gl_Position; everything else is
	# a fragment shader. glslc takes the stage from the extension.
	ext = ".vert" if re.search( r"\bgl_Position\s*=", body ) else ".frag"
	( out / ( name + ext ) ).write_text( body )
SHADERS_PY

	for shader in "$dir"/*.vert "$dir"/*.frag; do
		[ -e "$shader" ] || continue
		n=$(( n + 1 ))
		if ! glslc --target-env=opengl4.5 -fauto-map-locations \
			   "$shader" -o /dev/null 2>"$dir/err"; then
			printf '   %s does not compile\n' "$( basename "$shader" )"
			sed "s|$dir/||; s|^|      |" "$dir/err"
			bad=$(( bad + 1 ))
		fi
	done

	if [ "$n" -lt 2 ]; then
		# Fewer than the two shaders this repo has is a FAILURE, not a pass.
		# It means the extraction above has lost track of where the GLSL
		# lives, and a check that silently looks at nothing is worse than no
		# check at all.
		printf '   only %d shaders were extracted -- the extraction has gone stale\n' "$n"
		rm -rf "$dir"
		return 1
	fi

	if [ "$bad" -eq 0 ]; then
		printf '   %d shaders, all compile\n' "$n"
	fi
	rm -rf "$dir"
	return "$bad"
}

step "shaders"
if shaders_compile; then
	pass "every shader compiles"
else
	fail "a shader does not compile"
fi

#---------------------------------------------------------------------------
# The browser demo's copies of the shaders are still the shaders.
#
# demo/plugin.js carries the two GLSL strings from source/Shaders.cpp, and two
# copies of a shader drift quietly: a demo that renders a plausible picture
# looks exactly like one that renders the right one. Nothing else here would
# notice -- gltest drives the real plugin class and has no idea the page exists.
#---------------------------------------------------------------------------
step "demo"
if [ -f demo/tools/check_shaders.py ]; then
	if out="$( python3 demo/tools/check_shaders.py 2>&1 )"; then
		pass "$( printf '%s' "$out" | tail -1 )"
	else
		fail "the demo's shader copies have drifted from source/Shaders.cpp"
		printf '%s\n' "$out" | tail -12
	fi
else
	printf '   skipped: demo/tools/check_shaders.py is not present\n'
fi

#---------------------------------------------------------------------------
# A fresh universal Release build -- the one that ships. The dev build in
# build/ is arm64 only and is not what any of the binary checks below should
# be looking at.
#---------------------------------------------------------------------------
step "build"
if [ ! -d "$BUILD" ]; then
	cmake -B "$BUILD" -DCMAKE_BUILD_TYPE=Release >/dev/null 2>&1
fi
if cmake --build "$BUILD" --parallel >/dev/null 2>&1; then
	pass "universal Release build"
else
	fail "build failed -- run: cmake --build $BUILD"
	exit 1
fi

GLTEST="$BUILD/gltest"

step "suites"
for t in names defaults mixer delay crawl roll fader modes mutation alpha state clock; do
	if "$GLTEST" --$t >/dev/null 2>&1; then pass "gltest --$t"; else fail "gltest --$t"; fi
done

step "repeat"
# A crawl, a roll and a tear running, over a see-through layer, so anything
# that steps per draw instead of per elapsed time has something to move.
rep_dir="$( mktemp -d )"
rep_args=( --size 480x270 --frames 30 --input-b alpha --set "Clock Error=0.7" --set "Sync Quality=0.2" )
if "$GLTEST" "${rep_args[@]}" --out "$rep_dir/once.png" >/dev/null 2>&1 \
   && "$GLTEST" "${rep_args[@]}" --repeat 3 --out "$rep_dir/thrice.png" >/dev/null 2>&1; then
	if cmp -s "$rep_dir/once.png" "$rep_dir/thrice.png"; then
		pass "30 frames drawn once and drawn three times each are the same bytes"
	else
		fail "drawing each frame three times changes the picture -- something steps per draw, not per elapsed time"
	fi
else
	fail "gltest --repeat did not render"
fi
rm -rf "$rep_dir"

step "sweep"
if python3 tools/sweep.py --binary "$GLTEST" --size 480x270 >/tmp/genlock-sweep.txt 2>&1; then
	pass "$( tail -1 /tmp/genlock-sweep.txt )"
else
	echo "   *** dead controls, see /tmp/genlock-sweep.txt"
	tail -4 /tmp/genlock-sweep.txt | sed 's/^/   /'
	fail "tools/sweep.py reports a dead control"
fi

BUNDLE="$BUILD/Genlock.bundle"
BIN="$BUNDLE/Contents/MacOS/Genlock"

if [ "$(uname)" = "Darwin" ] && [ -d "$BUNDLE" ]; then
	step "registration"
	# `nm ... | grep -q X` FAILS when grep FINDS its match under
	# `set -o pipefail`: grep exits at once, nm takes SIGPIPE, and the
	# pipeline reports that failure. Capture and match instead of piping.
	syms=$(nm -gU "$BIN" 2>/dev/null)
	case "$syms" in
		*_plugMain*) pass "exports plugMain" ;;
		*) fail "no plugMain -- the bundle contains no plugin" ;;
	esac

	step "lipo"
	archs=$(lipo -archs "$BIN" 2>/dev/null)
	case "$archs" in *arm64*) pass "arm64 present" ;; *) fail "no arm64 (got: $archs)" ;; esac
	case "$archs" in *x86_64*) pass "x86_64 present" ;; *) fail "no x86_64 (got: $archs) -- a universal build was asked for" ;; esac

	step "plist"
	exe=$(/usr/libexec/PlistBuddy -c "Print :CFBundleExecutable" "$BUNDLE/Contents/Info.plist" 2>/dev/null)
	if [ -n "$exe" ] && [ -f "$BUNDLE/Contents/MacOS/$exe" ]; then
		pass "CFBundleExecutable ($exe) is on disk"
	else
		fail "CFBundleExecutable is '$exe' but no such binary exists -- codesign will fail after the tag"
	fi
	ident=$(/usr/libexec/PlistBuddy -c "Print :CFBundleIdentifier" "$BUNDLE/Contents/Info.plist" 2>/dev/null)
	if [ "$ident" = "com.stoatworks.ffgl.genlock" ]; then
		pass "CFBundleIdentifier is $ident"
	else
		fail "CFBundleIdentifier is '$ident'"
	fi

	step "codesign"
	tmp=$(mktemp -d)
	cp -R "$BUNDLE" "$tmp/" 2>/dev/null
	if codesign --force --sign - --timestamp=none "$tmp/Genlock.bundle" >/dev/null 2>&1; then
		pass "ad-hoc signs (the command the release job runs)"
	else
		fail "ad-hoc signing failed"
	fi
	rm -rf "$tmp"

	step "oxbow"
	# The name, id, type and input count as a HOST reads them. A bundle can
	# build, export plugMain and still register itself under the wrong name
	# or -- the one that matters here -- the wrong TYPE, and nothing else in
	# this script would notice.
	OXBOW="${OXBOW:-$OXBOW_REPO/build/oxbow}"
	if [ -x "$OXBOW" ]; then
		out=$("$OXBOW" probe "$BUNDLE" 2>&1)
		case "$out" in
			*"SW Genlock"*) pass "the host sees the name SW Genlock" ;;
			*) fail "wrong or missing name -- see: $OXBOW probe $BUNDLE" ;;
		esac
		case "$out" in
			*"GL01"*) pass "the host sees the id GL01" ;;
			*) fail "wrong or missing id" ;;
		esac
		case "$out" in
			*"type:        mixer"*) pass "the host sees a MIXER" ;;
			*) fail "wrong plugin type -- FF_MIXER is the 8th argument of CFFGLPluginInfo" ;;
		esac
		case "$out" in
			*"inputs:      2..2"*) pass "the host is told to give it two inputs" ;;
			*) fail "wrong input count -- SetMinInputs/SetMaxInputs are separate from the type" ;;
		esac
		# oxbow dlopens the bundle the way a host does, so the plugin's
		# load-time log line must now name the bundle's own binary. That is
		# the file-scope constructor running inside a real dlopen, and
		# Diag::modulePath answering with the image that was loaded rather
		# than with the harness.
		logged=$(cat "$GENLOCK_LOG_DIR"/*.log 2>/dev/null)
		case "$logged" in
			*"loaded from "*"Genlock.bundle/Contents/MacOS/Genlock"*)
				pass "a dlopen logs the path it was loaded from, at load time" ;;
			*) fail "no load-time line naming the bundle in $GENLOCK_LOG_DIR" ;;
		esac
	else
		printf '   skipped: oxbow not built at %s\n' "$OXBOW"
	fi
fi

step "bench"
"$GLTEST" --bench --frames 60 2>&1 | sed -n '3,8p' | sed 's/^/   /'

printf '\n'
if [ "$failures" -eq 0 ]; then
	printf '\033[32mall checks passed\033[0m\n'
else
	printf '\033[31m%d check(s) failed\033[0m\n' "$failures"
fi
exit $(( failures > 0 ? 1 : 0 ))
