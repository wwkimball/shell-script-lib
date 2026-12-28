#!/usr/bin/env bash
################################################################################
# Build the Docker image(s) for this project.
#
# External control variables:
# TMPDIR <string> The directory in which to create temporary files like baked
#                 Docker Compose files.  The default is the system's temporary
#                 directory.
# DOCKER_SCOUT_ENABLED <boolean> Whether to enable Docker Scout for the built
#                                images.  Default is false because Scout is
#                                not available in all Docker installations.
#
# Optional external assets:
# - build-pre.sh <DEPLOYMENT_STAGE> <BAKED_DOCKER_COMPOSE_FILE>
#   A script to run just before building the Docker image(s).  Such a script is
#   run in the same context as this script, so it can manipulate the baked
#   Docker Compose file before it is used but will have only a local copy
#   of the environment.  The script file must be in the project directory -- two
#   directory levels higher than the directory containing this parent script --
#   and be executable by the user running this script.  It will receive
#   the deployment stage name and the name of the baked Docker Compose file as
#   command-line arguments, in that order.  Using this script is optional and
#   is most useful for preparing the build directory structure.  DO NOT USE THIS
#   SCRIPT TO PERFORM ANY DOCKER OPERATIONS -- the images and containers will
#   not yet exist -- AND DO NOT ATTEMPT TO SET ANY ENVIRONMENT VARIABLES YOU
#   INTEND FOR THIS SCRIPT TO USE (because all such environment variable changes
#   will be discarded once your script ends).
# - build-post.sh <DEPLOYMENT_STAGE> <BAKED_DOCKER_COMPOSE_FILE>
#   A script to run after building the Docker image(s).  Such a script is run in
#   the same context as this script, so it will have a a local copy of the
#   environment, though any changes to the baked Docker Compose file will be
#   moot.  The script file must be in the project directory -- two directory
#   levels higher than the directory containing this parent script -- and be
#   executable by the user running this script.
# - build-post-<service>.sh
#   This is a script to run within the named service container after building
#   its Docker image.  It will receive no command-line arguments.  Running this
#   script will have NO EFFECT on the built image but rather only upon a local
#   instance of its container.  Further, this script will NOT have access to the
#   context of this parent script.  The container will be started to facilitate
#   script execution.  Place the script in the project directory, two levels
#   above the directory containing this script.  It need not be executable.  The
#   shell starts with errexit (set -e) enabled, so an unhandled command failure
#   will stop the hook before the next command runs.  A nonzero hook exit fails
#   the build with code 13.  Handle expected failures with if or ||.  Use `set
#   +e` to opt out.  Changes to files on writable bind mounts persist even if
#   the hook fails.  A failed development hook leaves its stopped container
#   for diagnostics until the next development build of that service.  In
#   all other stages, Docker removes the container on exit.
#
# Copyright 2021, 2024, 2025, 2026 William W. Kimball, Jr., MBA, MSIS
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
# Constants
MY_VERSION='2025.04.16-1'
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PROJECT_DIRECTORY="$(cd "${MY_DIRECTORY}/../../" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${PROJECT_DIRECTORY}/lib"}"
DOCKER_DIRECTORY="${PROJECT_DIRECTORY}/docker"
COMPOSE_BASE_FILE="${DOCKER_DIRECTORY}/docker-compose.yaml"
DEPLOY_STAGE_DEVELOPMENT=development
DEPLOY_STAGE_LAB=lab
DEPLOY_STAGE_QA=qa
DEPLOY_STAGE_STAGING=staging
DEPLOY_STAGE_PRODUCTION=production

# Derive the label key from the project directory.  Keep the full hook
# path as its value to distinguish projects that share the same name.
HOOK_LABEL=${PROJECT_DIRECTORY##*/}
HOOK_LABEL="${HOOK_LABEL//[![:alnum:]._-]/-}.development-hook"
readonly MY_VERSION MY_DIRECTORY PROJECT_DIRECTORY LIB_DIRECTORY \
	DOCKER_DIRECTORY COMPOSE_BASE_FILE DEPLOY_STAGE_DEVELOPMENT \
	DEPLOY_STAGE_LAB DEPLOY_STAGE_QA DEPLOY_STAGE_STAGING \
	DEPLOY_STAGE_PRODUCTION HOOK_LABEL

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
	echo "ERROR:  Failed to import shell helpers!" >&2
	exit 2
fi

# Check for Docker Scout enablement; any truthy value will do
_withDockerScout=false
if [ -n "${DOCKER_SCOUT_ENABLED}" ]; then
	if [[ "${DOCKER_SCOUT_ENABLED}" =~ ^[Tt][Rr][Uu][Ee]$ ]] || \
		[[ "${DOCKER_SCOUT_ENABLED}" =~ ^[Yy][Ee][Ss]$ ]] || \
		[[ "${DOCKER_SCOUT_ENABLED}" =~ ^[Oo][Nn]$ ]] || \
		[[ "${DOCKER_SCOUT_ENABLED}" =~ ^[1]$ ]]
	then
		_withDockerScout=true
	fi
fi

# Process command-line arguments, if there are any
_bakedDir="${TMPDIR:-$(dirname $(mktemp -u))}"
_buildWithCache=true
_cleanResources=false
_destroyVolumes=false
_retainImages=1
_deployStage=$DEPLOY_STAGE_DEVELOPMENT
_hasErrors=false
_imagesDirectory="${DOCKER_DIRECTORY}/images"
_imageVersionFile="${PROJECT_DIRECTORY}/VERSION"
_makePortable=true
_progressMode=auto
_pushImages=true
_saveBakedFile=false
_startEnvironment=false
while [ $# -gt 0 ]; do
	case $1 in
		-B|--no-build-cache)
			_buildWithCache=false
			;;

		-b|--baked)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_bakedDir="$2"
				_saveBakedFile=true
				shift
			fi
			;;

		-c|--clean)
			_cleanResources=true
			;;

		-d|--stage)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				if [[ "$2" =~ ^[Dd] ]]; then
					_deployStage=$DEPLOY_STAGE_DEVELOPMENT
					_pushImages=false
				elif [[ "$2" =~ ^[Ll] ]]; then
					_deployStage=$DEPLOY_STAGE_LAB
				elif [[ "$2" =~ ^[Qq] ]]; then
					_deployStage=$DEPLOY_STAGE_QA
				elif [[ "$2" =~ ^[Ss] ]]; then
					_deployStage=$DEPLOY_STAGE_STAGING
				elif [[ "$2" =~ ^[Pp] ]]; then
					_deployStage=$DEPLOY_STAGE_PRODUCTION
				else
					logError "Unsupported value, ${2}, for $1 option."
					_hasErrors=true
				fi
				shift
			fi
			;;

		-h|--help)
			cat <<EOHELP
$0 [OPTIONS] [--] [BUILD_SERVICE...]

Builds the Docker image(s) for this project.  OPTIONS include:
  -B, --no-build-cache
	   Do not use the Docker build cache when building the image(s).
  -b BAKED_DIR, --baked BAKED_DIR
       The directory in which to permanently save the baked Docker Compose file,
       taking the name of any selected override file.  Left unset, the system
       default temporary directory is used and the baked file is automatically
       destroyed when the script exits.
  -c, --clean
       Remove the stack and its images before building.  Preserve volumes
       unless you also specify --destroy-volumes.
  -d DEPLOY_STAGE, --stage DEPLOY_STAGE
       Indicate which deployment stage to run against.  This controls which
       Docker Compose override file is used based on the presence of the
       DEPLOY_STAGE string within the file name matching the pattern:
       docker-compose.DEPLOY_STAGE.yaml.  Must be one of:
         * ${DEPLOY_STAGE_DEVELOPMENT}
         * ${DEPLOY_STAGE_LAB}
         * ${DEPLOY_STAGE_QA}
         * ${DEPLOY_STAGE_STAGING}
         * ${DEPLOY_STAGE_PRODUCTION}
       The default is ${_deployStage}.  For the ${DEPLOY_STAGE_DEVELOPMENT}
       mode, this setting also implies that the --no-portable and --no-push
       options are set.  Development builds also stop the local stack before
       building and retain failed build hook containers for inspection.
  -h, --help
       Display this help message and exit.
  -I, --no-portable
       Do NOT save portable copies of the new image(s).  The default is to
       save portable copies of the new image(s).  Implied when DEPLOY_STAGE is
       ${DEPLOY_STAGE_DEVELOPMENT}.
  -i IMAGE_DIR, --images IMAGE_DIR
       The directory to save portable copies of the new image to.  Defaults to
       ${_imagesDirectory}.
  -P, --no-push
       Do NOT push the new image(s) to the Docker registry.  The default is
       to push the new image(s) to the registry.  Implied when DEPLOY_STAGE is
       ${DEPLOY_STAGE_DEVELOPMENT}.
  -p PROGRESS_MODE, --progress PROGRESS_MODE
       The Docker Compose progress mode to use while building the docker
	  image(s).  The default is ${_progressMode}.  Refer to the Docker Compose
	  documentation for the available options.  For continuity, when set to
	  'plain', the push step will also disable ANSI TTY formatting
	  (equivalent to passing '--ansi never' to 'docker compose push') to
	  reduce the chance of display-related errors on some terminals.
  -r VERSION_FILE, --version-file VERSION_FILE
       The file containing the base version number.  A version file is required
       in order to properly version and build-tag Docker images via this script.
       The default is:
       ${_imageVersionFile}.
  --retain-images COUNT
       Keep COUNT numbered releases per image name on the build host.
       The minimum and default are 1, which keeps only the current release.
       Use 2 or more to keep the previous release(s) as well.
  -S, --with-scout
       Enable Docker Scout security scanning for images built by this script.
       Because most Docker installations do not include Scout, this option is
       off by default.  You can externally control this option by setting the
       DOCKER_SCOUT_ENABLED environment variable to any "truthy" value.
  -s, --start
       Start the Docker environment after building.  The default is to NOT
       start the environment.  Note that some operations will start the
       environment automatically in order to perform their tasks.  In that
       case, setting this option will simply keep the environment running
       after the operation completes.  Implies --no-portable and --no-push.
  -v, --version
       Display the version of this script and exit.
  -y, --destroy-volumes
       Set with --clean to also remove the project's Compose volumes and their
       data.  Ignored when --clean is not also set.

BUILD_SERVICE   One or more space-delimited names of services to build.
                Defaults to all services defined in the Docker Compose file
                which have 'build' attributes.

EOHELP
			exit 0
			;;

		-I|--no-portable)
			_makePortable=false
			;;

		-i|--images)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_imagesDirectory="$2"
				shift
			fi
			;;

		-p|--progress)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_progressMode="$2"
				shift
			fi
			;;

		-P|--no-push)
			_pushImages=false
			;;

		-r|--version-file)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!" >&2
				_hasErrors=true
			else
				_imageVersionFile="$2"
				shift
			fi
			;;

		--retain-images)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				if [[ $2 =~ ^[1-9][0-9]{0,8}$ ]]; then
					_retainImages=$2
				else
					logError "Expected a positive integer for $1."
					_hasErrors=true
				fi
				shift
			fi
			;;

		-S|--with-scout)
			_withDockerScout=true
			;;

		-s|--start)
			_startEnvironment=true
			_makePortable=false
			_pushImages=false
			;;

		-v|--version)
			echo "$0 ${MY_VERSION}"
			exit 0
			;;

		-y|--destroy-volumes)
			_destroyVolumes=true
			;;

		--)	# Explicit end of options
			shift
			break
			;;

		-*)
			logError "Unknown option:  $1"
			_hasErrors=true
			;;

		*)	# Implicit end of options
			break
			;;
	esac

	shift
done

# Enforce:  --destroy-volumes may be set only with --clean
if $_destroyVolumes && ! $_cleanResources; then
	logWarning "Ignoring --destroy-volumes because --clean was not set."
	_destroyVolumes=false
fi

# Any remaining arguments are assumed to be the names of services to build
if [ 0 -lt $# ]; then
	buildServices=("$@")
	logInfo "Building only the following service(s):  ${buildServices[*]}"
fi

# Verify Docker is running
if ! docker info >/dev/null 2>&1; then
	logError "Docker is not running!" >&2
	_hasErrors=true
fi

# Verify Docker Compose is installed
if ! docker compose --version >/dev/null 2>&1; then
	logError "Docker Compose is not installed!" >&2
	_hasErrors=true
fi

# yamlpath (and Python 3) is required to parse various files
if ! yaml-get --version >/dev/null 2>&1; then
	logError "yamlpath (https://github.com/wwkimball/yamlpath?tab=readme-ov-file#installing) is not installed!" >&2
	_hasErrors=true
fi

# Get the base version number of the application
if [ ! -f "$_imageVersionFile" ]; then
	logError "Missing ${_imageVersionFile} file!" >&2
	_hasErrors=true
else
	baseVersion=$(head -1 "$_imageVersionFile")
	if [ -z "$baseVersion" ]; then
		logError "Version number not present in the first line of, ${_imageVersionFile}!" >&2
		_hasErrors=true
	fi
fi

# Bail if any system state or user input errors have been detected
if $_hasErrors; then
	exit 1
fi

# Identify the Docker Compose override files to use
overrideComposeFile="${DOCKER_DIRECTORY}/docker-compose.${_deployStage}.yaml"
if [ ! -f "$overrideComposeFile" ]; then
	overrideComposeFile=
fi

# Work from a pre-baked, possibly temporary Docker Compose file
bakedComposeFile=
if $_saveBakedFile; then
	bakedComposeFile="${_bakedDir}/docker-compose.${_deployStage}.baked.yaml"
	if [ ! -d "$_bakedDir" ]; then
		if ! mkdir -p "$_bakedDir"; then
			errorOut 24 "Unable to create ${_bakedDir}!"
		fi
	fi
	if [ -e "$bakedComposeFile" ]; then
		if ! rm -f "$bakedComposeFile"; then
			errorOut 25 "Unable to remove ${bakedComposeFile}!"
		fi
	fi
else
	if ! bakedComposeFile=$(mktemp); then
		errorOut 38 "Cannot allocate the temporary Compose file."
	fi
	trap "rm -f '$bakedComposeFile'" EXIT
fi
dynamicBakeComposeFile "$bakedComposeFile" "$_deployStage" "$DOCKER_DIRECTORY"
if [ 0 -ne $? ]; then
	noBakeErrorMessage="Unable to bake ${COMPOSE_BASE_FILE}"
	if [ -n "$overrideComposeFile" ]; then
		noBakeErrorMessage+=" with ${overrideComposeFile}"
	fi
	noBakeErrorMessage+="!"
	errorOut 3 "$noBakeErrorMessage"
fi

# When no services are specified, build all services having a build context
if [ 1 -gt ${#buildServices[@]} ]; then
	buildServices=($(yaml-get --nostdin --query='services.*.build[parent()][name()]' "$bakedComposeFile"))

	# There must be at least one service to build
	if [ 1 -gt ${#buildServices[@]} ]; then
		errorOut 26 "Could not determine the services to build!"
	else
		buildMessage="Building all service(s) defined in ${COMPOSE_BASE_FILE}"
		if [ -n "$overrideComposeFile" ]; then
			buildMessage+=" and ${overrideComposeFile}"
		fi
		buildMessage+=":  ${buildServices[*]}"
		logInfo "$buildMessage"
		unset buildMessage
	fi
fi

# Force certain options when running in development mode; these may not have
# been set explicitly by the user, but they are required for development.
isDevelopment=false
if [ "$_deployStage" == "$DEPLOY_STAGE_DEVELOPMENT" ]; then
	isDevelopment=true
	_makePortable=false
	_pushImages=false
fi

logInfo "Building version ${baseVersion} of the ${_deployStage} environment..."
infoText="  Using ${COMPOSE_BASE_FILE}"
if [ -f "$overrideComposeFile" ]; then
	infoText+=" and ${overrideComposeFile}"
fi
infoText+="."
logLine "$infoText"
echo

if $isDevelopment; then
	# Remove stopped diagnostics for the selected services before --clean
	# removes their images.  The hook itself may have since been deleted.
	for buildService in "${buildServices[@]}"; do
		hookPath="${PROJECT_DIRECTORY}/build-post-${buildService}.sh"
		if ! priorHooks=$(docker container ls --all --no-trunc --quiet \
			--filter status=exited \
			--filter "label=${HOOK_LABEL}=$hookPath")
		then
			errorOut 52 "Cannot list previous diagnostics for $buildService."
		fi

		for priorHook in $priorHooks; do
			# Leave a restarted container alone
			if ! docker container rm --volumes "$priorHook" >/dev/null; then
				errorOut 53 "Cannot remove diagnostic container $priorHook."
			fi
		done
	done
fi

# On request, clean the Docker environment
if $_cleanResources; then
	declare -a cleanOptions=(--remove-orphans --rmi all)
	if $_destroyVolumes; then
		cleanOptions+=(--volumes)
		logInfo "Cleaning the Docker environment (DESTROYING data volumes)..."
	else
		logInfo "Cleaning the Docker environment (preserving data volumes)..."
	fi

	if ! dockerCompose "$bakedComposeFile" "" \
		--profile "$_deployStage" down "${cleanOptions[@]}"
	then
		errorOut 4 "Failed to clean the Docker environment."
	fi
elif $isDevelopment; then
	if ! dockerCompose "$bakedComposeFile" "" \
		--profile "$_deployStage" stop
	then
		errorOut 5 "Failed to stop the Docker environment."
	fi
fi

# Always pull the latest ancilliary images
dockerCompose "$bakedComposeFile" "" \
	--profile "$_deployStage" \
	pull --ignore-buildable
if [ 0 -ne $? ]; then
	errorOut 6 "Failed to pull the latest Docker images."
fi

declare -a builtRefs=()

# A build without portable images must not leave an older list active
imageIDFile="${_imagesDirectory}/LAST-SAVED-IMAGE-IDS.txt"
if ! $_makePortable && [ -e "$imageIDFile" ]; then
	if ! rm -f -- "$imageIDFile"; then
		errorOut 28 "Cannot clear the previous portable image list."
	fi
fi

# Prepare a new list for portable builds
if $_makePortable; then
	if ! mkdir -p "$_imagesDirectory"; then
		errorOut 17 "Cannot create image directory ${_imagesDirectory}."
	fi

	# An empty list signals an incomplete build
	if ! : >"$imageIDFile"; then
		errorOut 29 "Cannot initialize portable image list, ${imageIDFile}!"
	fi
	declare -a portableImages=()
fi

# Build each new Docker image; switch to the project directory first to help
# resolve relative paths.  Note that the build context MUST BE the project
# directory lest Docker COPY commands fail to find files.  This is becuase
# Docker explicitly prohibits copying files from outside the build context and
# this project's main files are indeed outside the Docker build context, and
# reasonably so.
if ! cd "${PROJECT_DIRECTORY}"; then
	errorOut 39 "Cannot enter the project directory."
fi

# Run build-pre.sh when present and executable
buildPreScript="${PROJECT_DIRECTORY}/build-pre.sh"
logLine "Checking for pre-build script, ${buildPreScript}..."
if [ -f "$buildPreScript" ]; then
	if ! "$buildPreScript" "$_deployStage" "$bakedComposeFile"; then
		errorOut 7 "Failed to run pre-build script, ${buildPreScript}!  Is it executable?"
	fi
fi

###
# Remove the temporary file in which Docker recorded the hook container ID.
#
# @param string $1 The temporary directory created for this hook.
#
# @return integer The status of the directory removal.
##
function removeHookDirectory() {
	local hookDirectory=$1

	rm -f "${hookDirectory}/id"
	rmdir "$hookDirectory"
}

###
# Run a service's smoke test in a disposable container of the new image.
#
# Use a subshell so that the cleanup trap cannot replace the builder's trap.
# Stream the test output to the build log.  Keep failed test containers only
# during development.
#
# @param string $1 The name of the service under test.
# @param string $2 The versioned image to test.
# @param string $3 The path to the service's post-build script.
# @param string $@ The remaining arguments to docker run.
#
# @return integer One of:
#   0 on success.
#   13 if the test container failed.
#   54 if the temporary directory could not be created.
#   55 if the container ID could not be read.
#   56 if the successful test container could not be removed.
#   57 if Docker reported success without recording a container ID.
##
function runServiceHook() {
	local serviceName=$1
	local hookImage=$2
	local hookScript=$3
	local hookStatus hookDirectory hookID hookDetails
	shift 3
	local -a hookOptions=("$@")

	(
		if $isDevelopment; then
			if ! hookDirectory=$(mktemp -d); then
				logError "Cannot allocate a hook ID directory."
				return 54
			fi

			trap 'removeHookDirectory "$hookDirectory"' EXIT
			hookOptions+=(--label "${HOOK_LABEL}=${hookScript}")
			hookOptions+=(--cidfile "${hookDirectory}/id")
		else
			hookOptions+=(--rm)
		fi

		docker run "${hookOptions[@]}" "$hookImage" /bin/sh -e -s \
			<"${hookScript}"
		hookStatus=$?

		if $isDevelopment && [ -s "${hookDirectory}/id" ]; then
			if ! hookID=$(cat "${hookDirectory}/id"); then
				logError "Cannot read the hook container ID."
				return 55
			fi

			# Preserve the stopped container only when the test failed
			if [ "$hookStatus" -eq 0 ]; then
				if ! docker container rm --volumes "$hookID" \
					>/dev/null
				then
					logError "Cannot remove successful hook container $hookID."
					return 56
				fi
			elif hookDetails=$(docker container inspect \
				--format '{{.State.Status}} {{.Name}}' "$hookID")
			then
				case "$hookDetails" in
					exited\ *)
						logWarning "Kept container ${hookDetails#exited /}."
						logLine "Removed on the next development build" \
							"of ${serviceName}."
						logLine "    docker logs $hookID"
						logLine "    docker diff $hookID"
						logLine "    docker rm --volumes $hookID"
						;;

					created\ *)
						# Remove the container if the script never started
						if ! docker container rm --volumes "$hookID" \
							>/dev/null
						then
							logWarning "Check unstarted hook container $hookID."
						fi
						;;

					*)
						logWarning "Check container ${hookID} (${hookDetails})."
						;;
				esac
			fi
		elif $isDevelopment && [ "$hookStatus" -eq 0 ]; then
			logError "Docker returned no container ID for ${serviceName}."
			return 57
		fi

		if [ "$hookStatus" -ne 0 ]; then
			logError "Post-build hook ${hookScript} failed" \
				"(Docker status ${hookStatus})."
			return 13
		fi

		return 0
	)
}

for buildService in "${buildServices[@]}"; do
	# Identify the image name and version
	imageNameYAMLPath="services.${buildService}.image"
	imageComposeName=$(yaml-get --nostdin --query="$imageNameYAMLPath" "$bakedComposeFile")
	if [ 0 -ne $? ]; then
		missingImageNameMessage="Failed to get image name from ${COMPOSE_BASE_FILE}"
		if [ -n "$overrideComposeFile" ]; then
			missingImageNameMessage+=" and ${overrideComposeFile}"
		fi
		missingImageNameMessage+="!"
		errorOut 8 "$missingImageNameMessage"
	fi

	# Strip the version from the final path component.  Keep any port
	# number specified as part of the registry address.
	longDockerImageName=$imageComposeName
	if [[ ${imageComposeName##*/} == *:* ]]; then
		longDockerImageName=${imageComposeName%:*}
	fi
	shortDockerImageName=${longDockerImageName#*/}
	dockerImageBaseName=${shortDockerImageName##*/}			# Strip registry and repo
	dockerFileBaseName=${shortDockerImageName//\//-}		# Replace slashes with dashes

	# Identify the next available build number for each service's artifact
	buildNumber=$(getReleaseNumberForVersion "$dockerImageBaseName" "$baseVersion")
	if [ 0 -ne $? ]; then
		errorOut 9 "Could not determine the build number for ${dockerImageBaseName}!"
	fi
	dockerImageVersion="${baseVersion}-${buildNumber}"

	# Infer various reference and file names
	dockerImageRef="${longDockerImageName}:${dockerImageVersion}"
	portableFileName="${dockerFileBaseName}-${dockerImageVersion}.tar.bz"
	portableQualifiedFile="${_imagesDirectory}/${portableFileName}"

	# Check for two service names that produce the same archive name
	if $_makePortable; then
		for ((fileIndex=1; fileIndex<${#portableImages[@]}; fileIndex+=2)); do
			if [ "${portableImages[fileIndex]}" = "$portableQualifiedFile" ]
			then
				errorOut 30 "Two builds would overwrite the same archive," \
					"$portableQualifiedFile."
			fi
		done
	fi

	# Reset the version number for this service in the Docker Compose file
	logLine "Setting image to ${dockerImageRef} at ${imageNameYAMLPath} in ${bakedComposeFile}..."
	yaml-set --nostdin --change="$imageNameYAMLPath" --value="$dockerImageRef" "$bakedComposeFile"
	if [ 0 -ne $? ]; then
		errorOut 10 "Unable to update image in ${bakedComposeFile} to ${dockerImageRef}!"
	fi

	# Perform the actual build
	logCharLine "-"
	logInfo "Building version ${dockerImageVersion} of ${dockerImageBaseName} for ${buildService}..."

	# Build options; some are mandatory, some optional
	buildOptions="--pull"
	# Let the user choose whether to use the Docker build cache
	if ! $_buildWithCache; then
		buildOptions+=" --no-cache"
	fi

	if ! dockerCompose "$bakedComposeFile" "" \
		--profile "$_deployStage" \
		--progress "$_progressMode" \
		build $buildOptions ${buildService}
	then
		errorOut 11 "Docker build failed!"
	fi

	# Run build-post-<service>.sh within the container when present
	buildPostServiceScript="${PROJECT_DIRECTORY}/build-post-${buildService}.sh"
	if [ -f "$buildPostServiceScript" ]; then
		logInfo "Running post-build script, ${buildPostServiceScript}, in the ${buildService} container..."

		# Extract service configuration from the baked compose file
		serviceImagePath="services.${buildService}.image"
		serviceImage=$(yaml-get --nostdin --query="$serviceImagePath" "$bakedComposeFile")
		if [ 0 -ne $? ]; then
			errorOut 12 "Failed to get image name for service ${buildService} from ${bakedComposeFile}!"
		fi

		# Build docker run arguments from compose configuration
		declare -a dockerRunArgs=()
		dockerRunArgs+=(--interactive)  # Keep STDIN open for script input

		# Extract and add environment variables
		envVarsPath="services.${buildService}.environment"
		if yaml-get --nostdin --query="$envVarsPath" "$bakedComposeFile" >/dev/null 2>&1; then
			while IFS= read -r envVar; do
				if [[ "$envVar" =~ ^[^=]+= ]]; then
					# Environment variable with value
					dockerRunArgs+=(--env "$envVar")
				else
					# Environment variable name only (inherit from host)
					dockerRunArgs+=(--env "$envVar")
				fi
			done < <(yaml-get --nostdin --query="$envVarsPath.*" "$bakedComposeFile" 2>/dev/null | grep -v "^$")
		fi

		# Extract and add env_file entries
		envFilePath="services.${buildService}.env_file"
		if yaml-get --nostdin --query="$envFilePath" "$bakedComposeFile" >/dev/null 2>&1; then
			while IFS= read -r envFile; do
				if [ -n "$envFile" ] && [ -f "${DOCKER_DIRECTORY}/${envFile}" ]; then
					dockerRunArgs+=(--env-file "${DOCKER_DIRECTORY}/${envFile}")
				fi
			done < <(yaml-get --nostdin --query="$envFilePath.*" "$bakedComposeFile" 2>/dev/null)
		fi

		# Extract and mount secrets
		secretsPath="services.${buildService}.secrets"
		if yaml-get --nostdin --query="$secretsPath" "$bakedComposeFile" >/dev/null 2>&1; then
			while IFS= read -r secretName; do
				if [ -n "$secretName" ]; then
					# Get secret file path from the secrets section
					secretFilePath=$(yaml-get --nostdin --query="secrets.${secretName}.file" "$bakedComposeFile" 2>/dev/null)
					if [ -n "$secretFilePath" ] && [ -f "${DOCKER_DIRECTORY}/${secretFilePath}" ]; then
						dockerRunArgs+=(--mount "type=bind,source=${DOCKER_DIRECTORY}/${secretFilePath},target=/run/secrets/${secretName},readonly")
					fi
				fi
			done < <(yaml-get --nostdin --query="$secretsPath.*" "$bakedComposeFile" 2>/dev/null)
		fi

		# Extract and mount volumes
		volumesPath="services.${buildService}.volumes"
		if yaml-get --nostdin --query="$volumesPath" "$bakedComposeFile" >/dev/null 2>&1; then
			while IFS= read -r volumeDef; do
				logInfo "Processing volume definition:  ${volumeDef}"
				if [ -n "$volumeDef" ]; then
					# The result will be in single-line JSON form, similar to:
					# {"type": "bind", "source": "/Users/username/path", "target": "/target/path", "bind": {"create_host_path": true}}
					#
					# Only bind mounts are supported here
					volumeType=$(echo "$volumeDef" | yaml-get --query='type' 2>/dev/null)
					if [ "$volumeType" != "bind" ]; then
						logInfo "Skipping non-bind volume type, ${volumeType}."
						continue
					fi

					volumeSource=$(echo "$volumeDef" | yaml-get --query='source' 2>/dev/null)
					if [ -z "$volumeSource" ]; then
						logInfo "Skipping volume with no source."
						continue
					fi

					volumeTarget=$(echo "$volumeDef" | yaml-get --query='target' 2>/dev/null)
					if [ -z "$volumeTarget" ]; then
						logInfo "Skipping volume with no target."
						continue
					fi

					# Create the source path if it does not exist and create_host_path is true
					createHostPath=$(echo "$volumeDef" | yaml-get --query='bind.create_host_path' 2>/dev/null)
					if [ "$createHostPath" == "true" ] && [ ! -e "$volumeSource" ]; then
						mkdir -p "$volumeSource"
						if [ 0 -ne $? ]; then
							errorOut 20 "Could not create host path, ${volumeSource}, for volume mount!"
						fi
					fi

					if [ ! -e "$volumeSource" ]; then
						logInfo "Skipping volume with non-existent source, ${volumeSource}."
						continue
					fi

					# Preserve the access mode of the original bind mount
					mountSpec="type=bind,source=${volumeSource}"
					mountSpec+=",target=${volumeTarget}"
					if volumeReadOnly=$(printf '%s\n' "$volumeDef" |
						yaml-get --query='read_only' 2>/dev/null)
					then
						case "$volumeReadOnly" in
							[Tt]rue|1) mountSpec+=",readonly" ;;
							[Ff]alse|0) ;;
							*)
								errorOut 58 "Invalid read_only for" \
									"${volumeTarget}."
								;;
						esac
					elif [[ $volumeDef == *'"read_only"'* ]]; then
						errorOut 59 "Unknown read_only for ${volumeTarget}."
					fi
					dockerRunArgs+=(--mount "$mountSpec")
				else
					logInfo "Skipping empty volume definition."
				fi
			done < <(yaml-get --nostdin --query="$volumesPath.*" "$bakedComposeFile" 2>/dev/null)
		fi

		# Run the test script in a disposable container
		if runServiceHook "$buildService" "$serviceImage" \
			"$buildPostServiceScript" "${dockerRunArgs[@]}"
		then
			logInfo "Post-build script completed successfully."
		else
			exit $?
		fi
	fi

	# Show a brief security summary of the new image
	if $_withDockerScout; then
		logLine "Running Docker Scout quickview on the new image, ${dockerImageRef}..."
		docker scout quickview "local://${dockerImageRef}"
	fi

	# Tag this new image as latest
	logLine "Tagging the new image as latest..."
	docker image tag "${dockerImageRef}" "${longDockerImageName}:latest"
	if [ 0 -ne $? ]; then
		errorOut 14 "Could not tag the new image as latest!"
	fi

	builtRefs+=("$dockerImageRef")

	# Optionally push to the Docker registry
	if $_pushImages; then
		# Note that two pushes are required because Docker Compose will only
		# push the tag that is present in the Compose file, which is the
		# versioned tag.  We want to push both the versioned and latest tags.
		logInfo "Pushing the new versioned image to the registry..."

		# Map '--progress plain' to '--ansi never' for the push step to mitigate
		# "index out of range" errors for some Docker Registry, Image Name, and
		# TTY combinations.
		declare -a _extraPushArgs=()
		if [ "$_progressMode" = "plain" ]; then
			_extraPushArgs+=(--ansi never)
		fi

		if ! dockerCompose "$bakedComposeFile" "" \
			--profile "$_deployStage" \
			"${_extraPushArgs[@]}" \
			push "$buildService"
		then
			errorOut 15 "Could not push the new versioned image to the registry!"
		fi

		logLine "Pushing tag, latest, to the registry for the new image..."
		if ! docker push "${longDockerImageName}:latest"; then
			errorOut 16 "Could not push the 'latest' image to the registry!"
		fi
	else
		logLine "Skipping push of the new image to the registry."
	fi

	# --------------------------------------------------------------------------
	# Everything beyond this point is for exporting a portable image
	# --------------------------------------------------------------------------
	if ! $_makePortable; then
		logInfo "Skipping portable copy of the new image."
		continue
	fi

	logInfo "Saving a portable copy of the newest image, ${dockerImageRef}, as ${portableQualifiedFile}..."
	docker image save "$dockerImageRef" | bzip2 >"$portableQualifiedFile"
	archiveExitCodes=("${PIPESTATUS[@]}")
	if [ "${archiveExitCodes[0]}" -ne 0 ] ||
		[ "${archiveExitCodes[1]}" -ne 0 ]
	then
		rm -f -- "$portableQualifiedFile"
		if [ "${archiveExitCodes[0]}" -ne 0 ]; then
			errorOut 18 "Could not save the new image.  Exit code" \
				"${archiveExitCodes[0]}."
		fi
		errorOut 19 "Could not compress the new image.  Exit code" \
			"${archiveExitCodes[1]}."
	fi

	# Identify each archive by its versioned tag across Docker daemons
	portableImages+=("$dockerImageRef" "$portableQualifiedFile")

	# A prefix like app also matches app-proxy.  Keep every archive saved
	# by this build, even when the service names overlap.
	for oldArchive in "$_imagesDirectory"/"${dockerFileBaseName}"-*.tar.bz; do
		if [ ! -f "$oldArchive" ]; then
			continue
		fi
		for ((fileIndex=1; fileIndex<${#portableImages[@]}; fileIndex+=2)); do
			if [ "$oldArchive" = "${portableImages[fileIndex]}" ]; then
				# Keep this archive and check the next one
				continue 2
			fi
		done
		rm -f -- "$oldArchive"
	done

	cat <<EOF

You can import the new image using this command (it will be version-tagged):
	docker load -i ${portableFileName}

When you want the newly imported image to additionally be tagged 'latest', also
run:
	docker image tag ${dockerImageRef} ${longDockerImageName}:latest

EOF
done

# Replace the empty list only after every archive has been written
if $_makePortable; then
	if ! imageListTemp=$(mktemp "${imageIDFile}.XXXXXX"); then
		errorOut 32 "Could not create a temporary portable image list!"
	fi

	if ! printf '%s\t%s\n' "${portableImages[@]}" >"$imageListTemp"; then
		rm -f -- "$imageListTemp"
		errorOut 51 "Could not write the temporary portable image list!"
	fi

	if ! mv -f -- "$imageListTemp" "$imageIDFile"; then
		rm -f -- "$imageListTemp"
		errorOut 33 "Could not replace the portable image list!"
	fi
fi

# Run build-post.sh when present and executable
buildPostScript="${PROJECT_DIRECTORY}/build-post.sh"
logLine "Checking for post-build script, ${buildPostScript}..."
if [ -f "$buildPostScript" ]; then
	if ! "$buildPostScript" "$_deployStage" "$bakedComposeFile"; then
		errorOut 31 "Failed to run post-build script!  Is it executable?"
	fi
fi

# Always keep the current release.  Cull older numbered releases by tag in
# Docker's listing order.
releasePattern='^[0-9]+(\.[0-9]+)*([._-][[:alnum:]_.-]+)?-[0-9]+$'
for imageRef in "${builtRefs[@]}"; do
	imageRepository=${imageRef%:*}
	if ! releaseTags=$(docker image ls \
		--format '{{.Tag}}' "${imageRepository}:*")
	then
		errorOut 22 "Cannot list local images for $imageRepository."
	fi

	# Count the image just built as the first retained release
	retainedCount=1
	while IFS= read -r releaseTag; do
		if [ "$releaseTag" = "${imageRef##*:}" ]; then
			continue
		fi
		if [[ ! $releaseTag =~ $releasePattern ]]; then
			continue
		fi

		if (( retainedCount < _retainImages )); then
			((retainedCount++))
		else
			if ! docker image rm "${imageRepository}:${releaseTag}"; then
				logWarning "Could not retire ${imageRepository}:${releaseTag}."
			fi
		fi
	done <<<"$releaseTags"
done

# Let start.sh report startup and explain how to stop the environment
if $_startEnvironment; then
	if ! ./start.sh --stage "$_deployStage"; then
		errorOut 21 "Failed to start the environment!"
	fi
elif $isDevelopment; then
	logLine "\nYour ${_deployStage} images are built and ready!"
	logLine "To start the environment, run:"
	logLine "    ./start.sh --stage ${_deployStage}"
fi

# Summarize the build artifacts for CI
if ! $isDevelopment; then
	logLine "\nBuilt the following images for ${_deployStage}:"
	for imageRef in "${builtRefs[@]}"; do
		logLine "  * $imageRef"
	done

	if $_pushImages; then
		logLine "Pushed the versioned and latest tags to the registry."
	else
		logLine "Skipped the registry push."
	fi

	if $_makePortable; then
		logLine "Portable image list:  ${imageIDFile}"
	else
		logLine "Skipped portable image export."
	fi
fi
