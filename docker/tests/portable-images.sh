#!/usr/bin/env bash
################################################################################
# Test Docker Compose builds and deployments in a temporary project.
#
# Simulate Docker, SSH, and SCP locally.  Run this script with Bash, Python 3,
# YAML Path, and bzip2 installed.  The tests require no Docker daemon, remote
# credentials, or network connection.
#
# Copyright 2026 William W. Kimball, Jr., MBA, MSIS
#
# Licensed under the Apache License, Version 2.0 (the "License");
# you may not use this file except in compliance with the License.
# You may obtain a copy of the License at
#
#     http://www.apache.org/licenses/LICENSE-2.0
#
# Unless required by applicable law or agreed to in writing, software
# distributed under the License is distributed on an "AS IS" BASIS,
# WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
# See the License for the specific language governing permissions and
# limitations under the License.
################################################################################
# Stop on any unexpected failure or missing test input
set -euo pipefail

# Prepare an isolated project and a disposable copy of the library
LIBRARY_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
readonly LIBRARY_ROOT
testDirectory=$(mktemp -d)
trap 'rm -rf -- "$testDirectory"' EXIT
cd "$testDirectory"

mkdir -p bin lib docker
cp -R "$LIBRARY_ROOT"/{docker,logging,math,scm,ssh,versioning} \
	"${LIBRARY_ROOT}/shell-helpers.sh" lib/

# Use the simulated commands and keep release counters inside the project
export VERSION_DATA_DIR="${testDirectory}/releases" TMPDIR="$testDirectory"
export PATH="${testDirectory}/bin:$PATH"
export TEST_TRACE="${testDirectory}/events"
export STD_SHELL_LIB="${testDirectory}/lib"
REAL_COMPRESSOR=$(command -v bzip2)
export REAL_COMPRESSOR

# Include overlapping service names, a registry port, and a local image
printf '1.0.0\n' >VERSION
touch docker/.env compose.sh
cat >docker/docker-compose.yaml <<'YAML'
services:
  proxy:
    image: example.invalid:5443/team/app-proxy:latest
    build: {context: .}
  app:
    image: example.invalid:5443/team/app:latest
    build: {context: .}
  local:
    image: standalone:latest
    volumes:
      - {type: bind, source: ., target: /input, read_only: true}
      - {type: bind, source: ., target: /output}
    build: {context: .}
YAML

# Record startup and recovery operations for later assertions
cat >start.sh <<'STUB'
#!/bin/bash
echo start-new >>"$TEST_TRACE"
if [ "$FAIL_POINT" = read-start ]; then
	cat >"${TMPDIR}/start-input"
fi
test "$FAIL_POINT" != start
STUB

for hookName in stop deploy-pre-cutover deploy-verify deploy-rollback; do
	cat >"${hookName}.sh" <<'STUB'
#!/bin/bash
scriptName=$(basename "$0" .sh)
echo "$scriptName" >>"$TEST_TRACE"
if [ "$FAIL_POINT" = "read-${scriptName}" ]; then
	cat >"${TMPDIR}/${scriptName}-input"
fi
case "${FAIL_POINT}:${scriptName}" in
	rollback:deploy-verify|read-deploy-rollback:deploy-verify) exit 12 ;;
	rollback:deploy-rollback) exit 13 ;;
esac

test "$FAIL_POINT" != "$scriptName"
STUB
done

# Record Docker commands and inject only the requested failure
cat >bin/docker <<'STUB'
#!/usr/bin/env bash
echo "docker $*" >>"$TEST_TRACE"
case "$*" in
	compose*" stop"|compose*" down "*) test "$FAIL_POINT" != local-stop ;;
	"container ls "*)
		if [ "$FAIL_POINT" = list-hooks ]; then
			exit 41
		fi
		if [ -s "${TMPDIR}/diagnostic" ] &&
			[[ $* == *"label=$(cat "${TMPDIR}/diagnostic")" ]]
		then
			echo prior-hook
		fi
		;;

	"container rm --volumes prior-hook")
		if [ "$FAIL_POINT" = remove-hook ]; then
			exit 42
		fi
		rm "${TMPDIR}/diagnostic"
		;;

	"container rm --volumes new-hook")
		if [ "$FAIL_POINT" = remove-success ]; then
			exit 43
		fi
		rm "${TMPDIR}/diagnostic"
		;;

	"container inspect "*) echo 'exited /failed-test' ;;
	"run "*)
		while (( $# )); do
			case "$1" in
				/bin/sh)
					shift
					exec /bin/sh "$@"
					;;
				--label) printf '%s\n' "$2" >"${TMPDIR}/diagnostic" ;;
				--cidfile) printf 'new-hook' >"$2" ;;
			esac
			shift
		done
		echo "ERROR:  Missing hook shell." >&2
		exit 44
		;;

	info|"compose --version"|compose*" up "*|compose*" pull"*|\
	compose*" build "*|compose*" config --quiet") ;;
	compose*" config") cat docker/docker-compose.yaml ;;
	compose*" ps -q") echo abc ;;
	compose*" config --resolve-image-digests --format json")
		if [ "$FAIL_POINT" = registry ]; then
			exit 31
		fi
		# Reverse the service order and include two tags of the same image
		if [ "$FAIL_POINT" = services ]; then
			printf -v firstDigest 'sha256:%064d' 1
			printf -v secondDigest 'sha256:%064d' 2
			printf -v pinnedDigest 'sha256:%064d' 3
			cat <<JSON
{"services":{
  "42":{"image":"docker.io/library/cache@${pinnedDigest}"},
  "api-next":{"image":"example.invalid:5443/team/app@${secondDigest}"},
  "api.main":{"image":"example.invalid:5443/team/app:stable@${firstDigest}"}
}}
JSON
			exit 0
		fi

		if [ "$FAIL_POINT" = missing-service ]; then
			echo '{"services":{"other":{"image":"example.invalid/app"}}}'
			exit 0
		fi

		if [ "$FAIL_POINT" = bad-digest ]; then
			printf -v validDigest 'sha256:%064d' 4
			cat <<JSON
{"services":{
  "a":{"image":"docker.io/library/standalone@${validDigest}"},
  "b":{"image":"example.invalid:5443/app@sha256:broken"}
}}
JSON
			exit 0
		fi

		imagePath="docker.io/library/standalone:latest"
		printf '{"services":{"a":{"image":"%s@sha256:%064d"}}}\n' \
			"$imagePath" 3
		;;

	compose*" config --format json")
		if [ "$FAIL_POINT" = services ]; then
			printf -v pinnedDigest 'sha256:%064d' 3
			cat <<JSON
{"services":{
  "api.main":{"image":"example.invalid:5443/team/app:stable"},
  "api-next":{"image":"example.invalid:5443/team/app:next"},
  "42":{"image":"cache@${pinnedDigest}"}
}}
JSON
			exit 0
		fi

		if [ "$FAIL_POINT" = bad-digest ]; then
			echo '{"services":{"a":{"image":"standalone"},"b":{"image":"app"}}}'
			exit 0
		fi

		echo '{"services":{"a":{"image":"standalone:latest"}}}'
		;;

	compose*" config --images")
		sed -n 's/^ *image: //p' docker/docker-compose.yaml
		;;

	"image ls "*)
		printf '%s\n' latest 1.0.0-1 0.9.0-7 0.9.0-6 rollback-approved
		;;

	"image inspect "*)
		if [[ $FAIL_POINT == services && $* == *@sha256:* ]]; then
			inspectedRef=${!#}
			echo "${inspectedRef##*@}"
		else
			printf 'sha256:%064d\n' 1
		fi
		;;
	"image rm "*) ;;
	"image tag "*)
		if [ "$FAIL_POINT" = tag ] && [[ $4 == *team/app:latest ]]; then
			exit 32
		fi
		;;

	compose*" push "*) test "$FAIL_POINT" != push ;;
	"push "*) test "$FAIL_POINT" != latest ;;
	"pull "*) test "$FAIL_POINT" != pull ;;
	"image save "*)
		printf '%s\n' "$3"
		if [[ $FAIL_POINT == save && $3 == */app:* ]]; then
			exit 33
		fi
		;;

	"image load "*)
		if ! imageRef=$("$REAL_COMPRESSOR" -dc "$4"); then
			exit 34
		fi
		case "$FAIL_POINT" in
			load) exit 35 ;;
			ambiguous) echo "Loaded image: second:1" ;;
			registry) imageRef="other.invalid/${imageRef##*/}" ;;
			version) imageRef="${imageRef%:*}:0" ;;
		esac
		echo "Loaded image: $imageRef"
		;;

	*)
		echo "ERROR:  Unexpected Docker command:  $*" >&2
		exit 2
		;;
esac
STUB

# Simulate a compressor failure independently of the Docker save command
cat >bin/bzip2 <<'STUB'
#!/usr/bin/env bash
if [ "$FAIL_POINT" = compress ]; then
	cat >/dev/null
	exit 36
fi

exec "$REAL_COMPRESSOR" "$@"
STUB

# Run the remote activation script against the temporary project
cat >bin/ssh <<'STUB'
#!/usr/bin/env bash
echo ssh >>"$TEST_TRACE"
if [[ $* == *second.invalid* && $FAIL_POINT == second ]]; then
	exit 37
fi
bash -c "${!#}"
STUB

# Simulate a missing archive as well as an explicit copy failure
cat >bin/scp <<'STUB'
#!/usr/bin/env bash
if [ "$3" = -r ]; then
	remoteDir=${6#*:}
	if ! cp -R "$4" "$5" "$remoteDir"; then
		exit 47
	fi

	# Simulate a clean exit before the new stack has been verified.
	# Only modify the disposable remote copy of the activation script.
	if [ "$FAIL_POINT" = incomplete ]; then
		while IFS= read -r scriptLine; do
			printf '%s\n' "$scriptLine"
			if [ "$scriptLine" = candidateInstalled=true ]; then
				break
			fi
		done <"$5" >"${remoteDir}/activate-deployment.sh"
	fi
else
	if [ "$FAIL_POINT" = missing ]; then
		exit 0
	fi
	if [ "$FAIL_POINT" = copy ]; then
		exit 38
	fi
	cp "$3" "${4#*:}"
fi
STUB

chmod +x bin/*

# Include a space in the archive path to check argument quoting
imagesDirectory="${testDirectory}/portable images"
imageList="${imagesDirectory}/LAST-SAVED-IMAGE-IDS.txt"
buildCommand=(bash lib/docker/compose-build.sh
	--images "$imagesDirectory" --stage staging --no-push)
deployCommand=(bash lib/docker/compose-deploy.sh
	--images "$imagesDirectory" --stage staging --group "$(id -gn)"
	--dir "${testDirectory}/remote" --start)

###
# Give the command a terminal on STDOUT and disconnect STDIN.
#
# @param string $@ The command and arguments to run in a pseudo-terminal.
#
# @return integer The command's exit status.
##
function runWithTerminal() {
	local -a testCommand=("$@")

	python3 - "${testCommand[@]}" <<'PY'
import os
import pty
import sys

command = 'stty -onlcr; exec "$@" </dev/null'
status = pty.spawn(["bash", "-c", command, "test-build", *sys.argv[1:]])
sys.exit(os.waitstatus_to_exitcode(status))
PY
}

###
# Run a test command and check its exit status.
#
# @param integer $1 The expected exit status.
# @param string $2 The failure to simulate or an empty string for success.
# @param string $@ The remaining arguments form the command to test.
#
# @return integer 0 for the expected status or 39 for a mismatch.
# STDERR:  Report the command output and trace on a mismatch.
##
function runTest() {
	local expectedStatus=$1
	local failurePoint=$2
	local actualStatus
	shift 2

	# Export the failure selector only for this test and its child processes
	local -x FAIL_POINT="$failurePoint"
	: >"$TEST_TRACE"
	if "$@" >output 2>&1; then
		actualStatus=0
	else
		actualStatus=$?
	fi

	if [ "$actualStatus" != "$expectedStatus" ]; then
		cat output "$TEST_TRACE" >&2
		echo "ERROR:  Expected ${expectedStatus}, got ${actualStatus}" \
			"for ${failurePoint:-success}." >&2
		return 39
	fi

	return 0
}

###
# Check that a prohibited operation does not appear in the command trace.
#
# @param string $1 The extended regular expression to exclude.
#
# @return integer 0 if the expression was absent, 40 if it matched, or 46
#                 if the trace could not be searched.
# STDERR:  Report the offending trace on failure.
##
function assertTraceExcludes() {
	local tracePattern=$1

	if grep -Eq "$tracePattern" "$TEST_TRACE"; then
		echo "ERROR:  Unexpected operation matching ${tracePattern}." >&2
		cat "$TEST_TRACE" >&2
		return 40
	elif [ "$?" -ne 1 ]; then
		echo "ERROR:  Cannot check the command trace." >&2
		return 46
	fi

	return 0
}

# Check retention and archive paths for every service
runTest 0 '' "${buildCommand[@]}" --retain-images 2 proxy app local
assertTraceExcludes ' stop$|rm .*0.9.0-7|rm .*rollback|rmi|rm .*:latest'
assertTraceExcludes 'image rm .*:1[.]0[.]0-1$'
grep -q 'rm .*0.9.0-6' "$TEST_TRACE"
grep -Fxq 'Built the following images for staging:' output
grep -Fxq 'Skipped the registry push.' output
grep -Fxq "Portable image list:  ${imageList}" output
test "$(wc -l <"$imageList")" -eq 3
while IFS=$'\t' read -r imageRef archiveFile; do
	test -s "$archiveFile"
	grep -Fxq "  * $imageRef" output
done <"$imageList"
grep -q '^example.invalid:5443/team/app:1.0.0-1' "$imageList"

# Deploy the complete build to both hosts
runTest 0 '' "${deployCommand[@]}" target.invalid second.invalid
test "$(grep -cx start-new "$TEST_TRACE")" -eq 2
test ! -d remote.deploy-lock
test -z "$(find . -name 'remote.incoming.*' -print)"
grep -q 'tag .* example.invalid:5443/team/app:latest' "$TEST_TRACE"

# A command that reads to EOF must never receive the activation script
# or consume the caller's input.  Check the outcome even on status zero.
for scriptName in deploy-verify deploy-pre-cutover stop start; do
	runTest 0 "read-${scriptName}" "${deployCommand[@]}" target.invalid \
		<<<"private caller input"
	test -f "${scriptName}-input"
	test ! -s "${scriptName}-input"
	grep -q 'Deployment complete on ' output
	grep -qx deploy-verify "$TEST_TRACE"
	assertTraceExcludes '^deploy-rollback$'
	test ! -d remote.deploy-lock
done

# Leave the existing stack running on failures before cutover
printf '#!/bin/bash\necho start-old >>"$TEST_TRACE"\n' >remote/start.sh
for failureCase in copy:9 missing:81 load:81 registry:98 version:98 \
	ambiguous:98 deploy-pre-cutover:90
do
	runTest "${failureCase#*:}" "${failureCase%:*}" \
		"${deployCommand[@]}" target.invalid
	assertTraceExcludes '^(stop|start-new|start-old)$'
	test ! -d remote.deploy-lock
	test -z "$(find . -name 'remote.incoming.*' -print)"
done

# Restore the previous stack on failures after cutover begins
for failureCase in tag:94 start:95 deploy-verify:96; do
	runTest "${failureCase#*:}" "${failureCase%:*}" \
		"${deployCommand[@]}" target.invalid
	grep -qx deploy-rollback "$TEST_TRACE"
	grep -qx start-old "$TEST_TRACE"
	grep -q start-old remote/start.sh
done

# A recovery hook also needs an independent input stream
runTest 96 read-deploy-rollback "${deployCommand[@]}" target.invalid \
	<<<"private caller input"
test -f deploy-rollback-input
test ! -s deploy-rollback-input
grep -qx start-old "$TEST_TRACE"

# An unfinished cutover must fail even if rollback succeeded
runTest 107 incomplete "${deployCommand[@]}" target.invalid
grep -q 'Activation failed with status 107' output
grep -q 'Rollback completed for ' output
grep -qx start-old "$TEST_TRACE"
grep -q start-old remote/start.sh
test ! -d remote.deploy-lock

# Ordinary builds must fail immediately on either push error
pushCommand=(bash lib/docker/compose-build.sh
	--images "$imagesDirectory" --stage staging)
runTest 15 push "${pushCommand[@]}" local
assertTraceExcludes 'image save |^docker push '
runTest 16 latest "${pushCommand[@]}" local
assertTraceExcludes 'image save '
test "$(grep -c 'Built the following images' output)" -eq 0

runTest 0 '' "${pushCommand[@]}" proxy app local
grep -q ' push app$' "$TEST_TRACE"
grep -q '^docker push .*app:latest' "$TEST_TRACE"
grep -q 'image save ' "$TEST_TRACE"

# Report both failure codes when rollback itself fails
runTest 105 rollback "${deployCommand[@]}" target.invalid
grep -q 'Activation failed with status 96' output
grep -q 'Rollback failed with status 105' output
assertTraceExcludes '^start-old$'

# Reject invalid lists and missing or empty archives before opening SSH
cp "$imageList" "${imageList}.original"
printf 'old:1.0-1\tabcdef123456\tmissing\n' >"$imageList"
runTest 18 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^ssh$'

printf 'bad:latest\tmissing\n' >"$imageList"
runTest 22 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^ssh$'

printf 'valid:1.0-1\tmissing\n' >"$imageList"
runTest 23 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^ssh$'

touch empty.tar.bz
printf 'valid:1.0-1\tempty.tar.bz\n' >"$imageList"
runTest 24 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^ssh$'

mv "${imageList}.original" "$imageList"
printf 'bad row\n' >>"$imageList"
runTest 18 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^ssh$'

# Check that registry failures preserve the old stack and report the cause
runTest 85 registry "${deployCommand[@]}" --no-portable target.invalid
grep -q 'ERROR:  Cannot resolve the Compose image digests' output
assertTraceExcludes '^(stop|start-new|start-old)$'

runTest 87 pull "${deployCommand[@]}" --no-portable target.invalid
grep -q 'ERROR:  Cannot pull' output
assertTraceExcludes '^(stop|start-new|start-old)$'

# Check that a registry deployment pulls by digest
runTest 0 '' "${deployCommand[@]}" --no-portable target.invalid
grep -q 'pull .*@sha256:' "$TEST_TRACE"

# Verify service matching and registry ports independently of output order
runTest 0 services "${deployCommand[@]}" --no-portable target.invalid
printf -v firstDigest 'sha256:%064d' 1
printf -v secondDigest 'sha256:%064d' 2
printf -v pinnedDigest 'sha256:%064d' 3
repositoryName="example.invalid:5443/team/app"
grep -Fxq "docker pull ${repositoryName}@${firstDigest}" "$TEST_TRACE"
grep -Fxq "docker pull ${repositoryName}@${secondDigest}" "$TEST_TRACE"
grep -Fxq "docker pull docker.io/library/cache@${pinnedDigest}" "$TEST_TRACE"
grep -Fxq "docker image tag ${firstDigest} ${repositoryName}:stable" \
	"$TEST_TRACE"
grep -Fxq "docker image tag ${secondDigest} ${repositoryName}:next" \
	"$TEST_TRACE"
assertTraceExcludes 'image tag .*cache@'

# Check the entire plan before pulling even the first valid image
for failureCase in missing-service bad-digest; do
	runTest 99 "$failureCase" "${deployCommand[@]}" --no-portable \
		target.invalid
	assertTraceExcludes '^docker pull |^(stop|start-new|start-old)$'
done

# The minimum count removes older releases before deployment
runTest 0 '' "${buildCommand[@]}" --retain-images 1 proxy app local
grep -q 'image rm .*:0[.]9[.]0-7$' "$TEST_TRACE"
grep -q 'image rm .*:0[.]9[.]0-6$' "$TEST_TRACE"
assertTraceExcludes 'image rm .*:(latest|rollback-approved)$'

# Deployment leaves the builder's images alone even if a target fails
runTest 6 second "${deployCommand[@]}" target.invalid second.invalid
assertTraceExcludes '^docker image rm '
runTest 0 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes '^docker image rm '

# Leave the image list empty when export or compression fails
for failureCase in save:18 compress:19; do
	runTest "${failureCase#*:}" "${failureCase%:*}" \
		"${buildCommand[@]}" proxy app local
	test ! -s "$imageList"
	runTest 17 '' "${deployCommand[@]}" target.invalid
	assertTraceExcludes '^ssh$'
done

# CLI errors accumulate before the shared validation exit
for scriptName in build deploy start stop; do
	runTest 1 '' bash "lib/docker/compose-${scriptName}.sh" \
		--stage invalid --unknown
	grep -q 'Unsupported value, invalid' output
	grep -q 'Unknown option' output
	assertTraceExcludes ' build | stop$| down | up |^ssh$'
done

runTest 1 '' "${buildCommand[@]}" --retain-images 0 --clean local
grep -Fq 'Expected a positive integer for --retain-images.' output
assertTraceExcludes ' down | stop$| build |image rm '
runTest 1 '' "${buildCommand[@]}" --retain-images -1 \
	--version-file missing.version local
grep -Fq 'Expected a positive integer for --retain-images.' output
grep -q 'Missing missing.version file' output
runTest 1 '' "${buildCommand[@]}" --retain-images
grep -q 'Missing value for --retain-images' output

# Reject a file where an image directory is required
touch invalid-directory
runTest 17 '' "${buildCommand[@]}" --images invalid-directory local

# The default count also removes both older releases
runTest 0 '' "${buildCommand[@]}" local
grep -Fxq 'docker image rm standalone:0.9.0-7' "$TEST_TRACE"
grep -Fxq 'docker image rm standalone:0.9.0-6' "$TEST_TRACE"
assertTraceExcludes 'image rm .*:(latest|rollback-approved)$'
test -s "$imageList"

# A registry-only build must never select an older archive on deployment
runTest 0 '' "${pushCommand[@]}" --no-portable local
test ! -e "$imageList"
assertTraceExcludes 'image save '
grep -Fxq 'Pushed the versioned and latest tags to the registry.' output
grep -Fxq 'Skipped portable image export.' output
runTest 0 '' "${deployCommand[@]}" target.invalid
assertTraceExcludes 'image load'
grep -q 'pull .*@sha256:' "$TEST_TRACE"

mkdir "$imageList"
runTest 28 '' "${pushCommand[@]}" --no-portable local
rmdir "$imageList"

# Preserve volumes even in production with redirected output
cleanCommand='down --remove-orphans --rmi all'
runTest 0 '' "${buildCommand[@]}" --stage production --clean local
grep -q " --profile production $cleanCommand$" "$TEST_TRACE"
assertTraceExcludes ' stop$|container (ls|rm) |--volumes'

# Abort before building if cleanup fails without a terminal
runTest 4 local-stop "${buildCommand[@]}" -c local
assertTraceExcludes ' pull | build | stop$'

# Exercise the same library entry points a developer wrapper invokes
cat >stop.sh <<'STUB'
#!/bin/bash
echo "wrapper-stop $*" >>"$TEST_TRACE"
exec bash lib/docker/compose-stop.sh "$@"
STUB

cat >start.sh <<'STUB'
#!/bin/bash
echo "wrapper-start $*" >>"$TEST_TRACE"
if [ "$FAIL_POINT" = local-start ]; then
	exit 17
fi
exec bash lib/docker/compose-start.sh "$@"
STUB

cat >stop-post.sh <<'STUB'
#!/bin/bash
echo "post-stop $1" >>"$TEST_TRACE"
STUB
chmod +x start.sh stop.sh stop-post.sh

# A normal stop and a stop with only --destroy-volumes must preserve the stack
runTest 0 '' ./stop.sh
grep -q ' stop$' "$TEST_TRACE"
assertTraceExcludes ' down |--volumes'

runTest 0 '' ./stop.sh --destroy-volumes
grep -Eq 'Ignoring --destroy-volumes .*--clean' output
grep -q ' stop$' "$TEST_TRACE"
grep -qx 'post-stop development' "$TEST_TRACE"
assertTraceExcludes ' down |--volumes'

# A build with only -y must warn and continue without cleanup
runTest 0 '' "${buildCommand[@]}" -y local
grep -Eq 'Ignoring --destroy-volumes .*--clean' output
grep -q ' build ' "$TEST_TRACE"
assertTraceExcludes ' down | stop$|--volumes'

# Require both options for volume removal in either order
runTest 0 '' ./stop.sh -c
grep -q " --profile development $cleanCommand$" "$TEST_TRACE"
assertTraceExcludes ' stop$|--volumes'

for scriptName in build stop; do
	if [ "$scriptName" = build ]; then
		testCommand=("${buildCommand[@]}")
	else
		testCommand=(./stop.sh --stage staging)
	fi

	runTest 0 '' "${testCommand[@]}" --clean --destroy-volumes
	grep -q " --profile staging $cleanCommand --volumes$" "$TEST_TRACE"

	runTest 0 '' runWithTerminal "${testCommand[@]}" -y -c
	grep -q " --profile staging $cleanCommand --volumes$" "$TEST_TRACE"
done

runTest 4 local-stop ./stop.sh --clean --destroy-volumes
assertTraceExcludes 'post-stop'

# Omitting the stage selects development even with redirected output
defaultBuild=(bash lib/docker/compose-build.sh --images "$imagesDirectory")
runTest 0 '' "${defaultBuild[@]}" local
grep -q ' --profile development stop$' "$TEST_TRACE"
assertTraceExcludes ' down | push |image save |wrapper-start'
grep -Fxq 'Your development images are built and ready!' output
grep -Fxq '    ./start.sh --stage development' output
test "$(grep -c 'Built the following images' output)" -eq 0

# Check explicit development with a terminal on STDOUT
developmentBuild=("${defaultBuild[@]}" --stage development)
terminalBuild=(runWithTerminal "${developmentBuild[@]}")
runTest 0 '' "${terminalBuild[@]}" local
grep -q ' stop$' "$TEST_TRACE"
assertTraceExcludes 'wrapper-stop|post-stop'
assertTraceExcludes 'wrapper-start| down | up '

runTest 0 '' "${terminalBuild[@]}" --clean --start local
grep -q " --profile development $cleanCommand$" "$TEST_TRACE"
grep -qx 'wrapper-start --stage development' "$TEST_TRACE"
grep -q ' up --detach' "$TEST_TRACE"
assertTraceExcludes 'wrapper-stop|post-stop'

# Check failures during local cleanup, shutdown, and startup
runTest 5 local-stop "${terminalBuild[@]}" --start local
assertTraceExcludes ' build |wrapper-start'
runTest 4 local-stop "${terminalBuild[@]}" --clean local
runTest 21 local-start "${terminalBuild[@]}" --start local
grep -Fq 'Failed to start the environment!' output
test "$(grep -Ec 'built and ready|up and running' output)" -eq 0

# Other stages require an explicit request to remove the stack
for deployStage in lab qa staging production; do
	stageBuild=(runWithTerminal "${buildCommand[@]}" --stage "$deployStage")
	runTest 0 '' "${stageBuild[@]}" local
	grep -Fq "Built the following images for ${deployStage}:" output
	test "$(grep -Ec 'The local container|[.]/(start|stop)[.]sh' output)" -eq 0
	assertTraceExcludes 'wrapper-stop|post-stop|wrapper-start'
	assertTraceExcludes ' stop$| down | up '
	assertTraceExcludes 'container (ls|rm) '

	runTest 0 '' "${stageBuild[@]}" --clean local
	grep -q " --profile $deployStage $cleanCommand$" "$TEST_TRACE"
	assertTraceExcludes 'wrapper-stop|post-stop|wrapper-start'
	assertTraceExcludes ' stop$| up |container (ls|rm) '
done

# A failed test prevents image pushes, startup, and subsequent hooks.
# Only the next development build of the same service in the same project
# directory removes the retained container.
cat >build-post-local.sh <<'HOOK'
echo smoke-test-output
exit 23
HOOK
runTest 13 '' "${terminalBuild[@]}" --start local
grep -q 'smoke-test-output' output
grep -q 'Docker status 23' output
grep -q 'failed-test' output
grep -q 'docker logs new-hook' output
grep -q 'docker diff new-hook' output
grep -q 'docker rm --volumes new-hook' output
grep -q 'target=/input,readonly ' "$TEST_TRACE"
grep -q 'target=/output ' "$TEST_TRACE"

# Check both the project label and the exact service hook path
hookLabel="${PWD##*/}.development-hook"
grep -Fxq "${hookLabel}=${PWD}/build-post-local.sh" diagnostic
assertTraceExcludes 'wrapper-start|image tag |container rm | --rm '
assertTraceExcludes ' push |image save '

# Leave the container from a different project directory alone
printf '%s=%s\n' "$hookLabel" "/other/${PWD##*/}/build-post-local.sh" \
	>diagnostic
mv build-post-local.sh saved-hook.sh
runTest 0 '' "${terminalBuild[@]}" local
assertTraceExcludes 'container rm '
mv saved-hook.sh build-post-local.sh
printf '%s=%s\n' "$hookLabel" "${PWD}/build-post-local.sh" >diagnostic

# Keep diagnostics for other services
runTest 0 '' "${terminalBuild[@]}" app
test -s diagnostic
assertTraceExcludes 'container rm '

# A redirected development build replaces the prior diagnostic on failure
runTest 13 '' "${developmentBuild[@]}" local
grep -q ' --profile development stop$' "$TEST_TRACE"
grep -qx 'docker container rm --volumes prior-hook' "$TEST_TRACE"
grep -q 'docker logs new-hook' output
grep -Fxq "${hookLabel}=${PWD}/build-post-local.sh" diagnostic
assertTraceExcludes ' down | --rm |container rm --volumes new-hook'

# The default stage retains diagnostics even after explicit stack cleanup
runTest 13 '' "${defaultBuild[@]}" --clean local
grep -q " --profile development $cleanCommand$" "$TEST_TRACE"
grep -q 'smoke-test-output' output
grep -q 'run .*--cidfile ' "$TEST_TRACE"
grep -Fxq "${hookLabel}=${PWD}/build-post-local.sh" diagnostic
assertTraceExcludes ' stop$| --rm |image tag |container rm --volumes new-hook'

# Check that a staging build removes failed test containers
runTest 13 '' runWithTerminal "${pushCommand[@]}" local
grep -q 'smoke-test-output' output
grep -q 'run .*--rm ' "$TEST_TRACE"
assertTraceExcludes 'container (ls|rm) |image tag | push |image save '
test -s diagnostic

# Clean up diagnostics even if the service hook was removed
runTest 52 list-hooks "${terminalBuild[@]}" local
runTest 53 remove-hook "${terminalBuild[@]}" local
assertTraceExcludes ' build | stop$'
rm build-post-local.sh
runTest 0 '' "${terminalBuild[@]}" --clean local
grep -q 'container ls .*status=exited' "$TEST_TRACE"
grep -qx 'docker container rm --volumes prior-hook' "$TEST_TRACE"
test ! -e diagnostic

# Exercise the shell options supplied by the builder without declaring
# errexit in the hook.  A later echo must never hide the failed test.
cat >build-post-local.sh <<'HOOK'
false
echo masked-failure
HOOK
runTest 13 '' "${terminalBuild[@]}" --start local
grep -q 'Docker status 1' output
if grep -q 'masked-failure' output; then
	echo "ERROR:  An unhandled hook failure did not stop the test." >&2
	exit 45
fi
test -s diagnostic
assertTraceExcludes 'wrapper-start|image tag '

# Allow the hook to handle an expected failure explicitly
cat >build-post-local.sh <<'HOOK'
if ! false; then
	echo handled-failure
fi
echo success
HOOK
runTest 0 '' "${terminalBuild[@]}" --start local
grep -qx 'handled-failure' output
grep -qx 'success' output
grep -qx 'docker container rm --volumes new-hook' "$TEST_TRACE"
grep -qx 'wrapper-start --stage development' "$TEST_TRACE"
test ! -e diagnostic

# Redirecting development output leaves startup and cleanup unchanged
runTest 0 '' "${developmentBuild[@]}" --start local
test "$(grep -Fc './stop.sh --stage development' output)" -eq 1
test "$(grep -Ec 'The local container|[.]/start[.]sh --stage' output)" -eq 0
grep -q ' --profile development stop$' "$TEST_TRACE"
grep -qx 'wrapper-start --stage development' "$TEST_TRACE"
grep -qx 'docker container rm --volumes new-hook' "$TEST_TRACE"
test ! -e diagnostic

# Other stages remove hook containers and still honor explicit startup
runTest 0 '' "${buildCommand[@]}" --start local
grep -Fxq 'Built the following images for staging:' output
grep -Fxq 'Skipped the registry push.' output
grep -Fxq 'Skipped portable image export.' output
grep -qx 'wrapper-start --stage staging' "$TEST_TRACE"
grep -q 'run .*--rm ' "$TEST_TRACE"
assertTraceExcludes 'container (ls|rm) |--cidfile| stop$| down '

runTest 56 remove-success "${terminalBuild[@]}" local
assertTraceExcludes 'image tag '

echo "Portable image and service hook tests passed."
