#!/usr/bin/env bash
################################################################################
# Deploy this project to a remote server.
#
# A pre-baked Docker Compose configuration file is copied to the remote host
# (obviating the various .env* files).  Portable image files are copied to the
# remote host and registered with Docker unless the --no-portable option is
# specified.  An overlay directory, deploy.d, may be used to copy files to the
# remote host en-masse.
#
# Optional external assets:
# - deploy-pre.sh <DEPLOYMENT_STAGE> <BAKED_DOCKER_COMPOSE_FILE>
#   A script to run just before deploying the Docker image(s).  Such a script is
#   run in the same context as this script, so it can manipulate the baked
#   Docker Compose file before it is used but will have only a local copy
#   of the environment.  The script file must be in the project directory -- two
#   directory levels higher than the directory containing this parent script --
#   and be executable by the user running this script.  It will receive
#   the deployment stage name and the name of the baked Docker Compose file as
#   command-line arguments, in that order.  Using this script is optional and
#   is most useful for making deployment-specific changes to the baked Docker
#   Compose file.  DO NOT ATTEMPT TO SET ANY ENVIRONMENT VARIABLES YOU INTEND
#   FOR THIS SCRIPT TO USE (because all such environment variable changes will
#   be discarded once your script ends).
# - deploy-pre-cutover.sh, deploy-verify.sh, and deploy-rollback.sh
#   These optional scripts run on the destination.  Each receives the stage,
#   baked Compose file, deployment directory, and backup directory, in that
#   order.  The first can prevent shutdown.  The second verifies startup.
#   The last can prevent a restart after a failed deployment.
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
MY_VERSION='2025.04.29-1'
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
readonly MY_VERSION MY_DIRECTORY PROJECT_DIRECTORY LIB_DIRECTORY \
	DOCKER_DIRECTORY COMPOSE_BASE_FILE DEPLOY_STAGE_DEVELOPMENT \
	DEPLOY_STAGE_LAB DEPLOY_STAGE_QA DEPLOY_STAGE_STAGING \
	DEPLOY_STAGE_PRODUCTION

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
	echo "ERROR:  Failed to import shell helpers!" >&2
	exit 2
fi

# Process command-line arguments
_deployAsUser=$(whoami)
_deployPortable=true
_deployStage=$DEPLOY_STAGE_DEVELOPMENT
_deployToHosts=()
_destinationDir=/docker/$(basename "${PROJECT_DIRECTORY}")
_dockerGroup=docker
_hasErrors=false
_imagesDirectory="${DOCKER_DIRECTORY}/images"
_startStack=false
while [ $# -gt 0 ]; do
	case $1 in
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

		-g|--group)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_dockerGroup="$2"
			fi
			shift
			;;

		-h|--help)
			cat <<EOF
Usage: $0 [OPTIONS] [--] HOST...

Options:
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
       The default is ${_deployStage}.
  -g DOCKER_GROUP, --group DOCKER_GROUP
       Remote, non-root group whose members are allowed to execute Docker
       commands (default:  ${_dockerGroup})
  -h, --help
       Display this help message and exit
  -P, --no-portable
       Do NOT deploy portable copies of the image(s).  The default is to
       deploy portable copies of the new image(s) when they exist at
       PORTABLE_DIR.
  -i IMAGE_DIR, --images IMAGE_DIR
       The directory where locally-built images are stored.  Defaults to:
       ${_imagesDirectory}
  -r REMOTE_DIR, --dir REMOTE_DIR
       Destination directory on the remote host.  Defaults to:
       ${_destinationDir}
  -s, --start
       Start the service stack after deployment.
  -u, --user
       The user to use when deploying to the remote host.  The default is
	   the current user:
	   ${_deployAsUser}
  -v, --version
       Display the version number and exit

Arguments:
     HOST  Space-delimited list of hosts to deploy to.  At least one host must
           be specified.
EOF
			exit 0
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

		-P|--no-portable)
			_deployPortable=false
			;;

		-r|--dir)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_destinationDir="$2"
			fi
			shift
			;;

		-s|--start)
			_startStack=true
			;;

		-u|--user)
			if [ -z "$2" ]; then
				logError "Missing value for $1 option!"
				_hasErrors=true
			else
				_deployAsUser="$2"
			fi
			shift
			;;

		-v|--version)
			logLine "$MY_VERSION"
			exit 0
			;;

		--)	# Optional explicit end of options
			shift
			break
			;;

		-*)
			logError "Unknown option:  $1"
			_hasErrors=true
			;;

		*)	# Implicit end of options
			break;
			;;
	esac
	shift
done

# Any remaining arguments are hosts to deploy to
if [ $# -gt 0 ]; then
	_deployToHosts=("$@")
fi

# There must be at least one deploy host
if [ ${#_deployToHosts[@]} -eq 0 ]; then
	logError "At least one deployment HOST must be specified!"
	_hasErrors=true
fi

# Bail if there are any errors
if $_hasErrors; then
	exit 1
fi

# Identify whether there are any new images to deploy
imageIDFile="${_imagesDirectory}/LAST-SAVED-IMAGE-IDS.txt"
if $_deployPortable; then
	if [ ! -f "$imageIDFile" ]; then
		logWarning "Image deployment requested, but no image ID file found at ${imageIDFile}.  To suppress this warning, disable portable deployment or build the image(s) to ${_imagesDirectory}." >&2
		_deployPortable=false
	fi
fi

# Build a temporary filesystem to hold the Docker Compose file and other files
if ! bundleDir=$(mktemp -d); then
	errorOut 12 "Cannot allocate the temporary deployment directory."
fi
virtualRootDir="${bundleDir}/stack"
virtualLibDir="${virtualRootDir}/lib"
virtualDockerDir="${virtualRootDir}/docker"
trap 'rm -rf -- "$bundleDir"' EXIT
if ! mkdir -p "$virtualDockerDir"; then
	errorOut 21 "Cannot create the staging directory."
fi

# Copy the project scripts and their supporting library
cp "${PROJECT_DIRECTORY}"/compose.sh "${virtualRootDir}/" 2>/dev/null
cp "${PROJECT_DIRECTORY}"/{start,start-*}.sh "${virtualRootDir}/" 2>/dev/null
cp "${PROJECT_DIRECTORY}"/{stop,stop-*}.sh "${virtualRootDir}/" 2>/dev/null
if ! cp -r "${PROJECT_DIRECTORY}"/lib "${virtualLibDir}/"; then
	errorOut 13 "Cannot stage the library."
fi

# Identify the Docker Compose override files to use
overrideComposeFile="${DOCKER_DIRECTORY}/docker-compose.${_deployStage}.yaml"
if [ ! -f "$overrideComposeFile" ]; then
	overrideComposeFile=
fi

# Bake the Docker Compose configuration file into the temporary, virtual
# directory structure.  The baked file MUST be named "docker-compose.yaml" for
# Docker Compose to find it.
logLine "Baking the Docker Compose configuration file..."
bakedComposeFile="${virtualDockerDir}/docker-compose.yaml"
dynamicBakeComposeFile "$bakedComposeFile" "$_deployStage" "$DOCKER_DIRECTORY"
if [ 0 -ne $? ]; then
	noBakeErrorMessage="Unable to bake ${COMPOSE_BASE_FILE}"
	if [ -n "$overrideComposeFile" ]; then
		noBakeErrorMessage+=" with ${overrideComposeFile}"
	fi
	noBakeErrorMessage+="!"
	errorOut 3 "$noBakeErrorMessage"
fi

# Run deploy-pre.sh when present and executable
deployPreScript="${PROJECT_DIRECTORY}/deploy-pre.sh"
logLine "Checking for pre-deployment script: ${deployPreScript}..."
if [ -f "$deployPreScript" ]; then
	logInfo "Running pre-deployment script: ${deployPreScript}..."
	if ! "$deployPreScript" "$_deployStage" "$bakedComposeFile"; then
		errorOut 4 "Failed to run deploy-pre.sh script, ${deployPreScript}!  Is it executable?"
	fi
fi

# Remove all build contexts and profiles from the baked configuration
logLine "Removing build contexts and service profiles from the baked Docker Compose configuration file..."
yaml-set --nostdin --delete --change='services.*.build' "$bakedComposeFile" 2>/dev/null
yaml-set --nostdin --delete --change='services.*.profiles' "$bakedComposeFile" 2>/dev/null

# Allow the user to copy an entire directory en-masse to the remote host; this
# is treated as an overlay to the virtual filesystem.
deployOverlayDir="${PROJECT_DIRECTORY}/deploy.d"
if [ -d "${deployOverlayDir}" ]; then
	logInfo "Copying overlay files from ${deployOverlayDir} to ${virtualRootDir}..."
	if ! cp -R "${deployOverlayDir}/." "${virtualRootDir}/"; then
		errorOut 14 "Cannot stage the overlay."
	fi
fi

# Remove all Git tracking files from the virtual filesystem
find "${virtualRootDir}" -name '.git*' -exec rm -rf {} \;

# Check for the remote activation script before contacting any destination
remoteScript="${LIB_DIRECTORY}/docker/scripts/activate-deployment.sh"
if [ ! -f "$remoteScript" ] || [ ! -r "$remoteScript" ]; then
	errorOut 15 "Missing remote deployment script!"
fi

# Include the optional project scripts that run on the destination
for hookName in deploy-pre-cutover.sh deploy-verify.sh deploy-rollback.sh; do
	if [ -f "${PROJECT_DIRECTORY}/${hookName}" ]; then
		if ! cp "${PROJECT_DIRECTORY}/${hookName}" "${virtualRootDir}/"; then
			errorOut 16 "Cannot stage $hookName."
		fi
	fi
done

# Check every entry before copying the first archive
imagePattern='^[[:alnum:]][[:alnum:]._:/-]*:[[:alnum:]_.-]+$'
declare -a portableRefs=()
declare -a portableFiles=()
if $_deployPortable; then
	if [ ! -s "$imageIDFile" ]; then
		errorOut 17 "Incomplete portable build.  Rebuild before deploying."
	fi

	while IFS= read -r manifestRow || [ -n "$manifestRow" ]; do
		imageRef=${manifestRow%%$'\t'*}
		archiveFile=${manifestRow#*$'\t'}
		if [[ $manifestRow != *$'\t'* || $archiveFile == *$'\t'* ]]; then
			errorOut 18 "Expected exactly two fields in $imageIDFile."
		fi
		if [[ ! $imageRef =~ $imagePattern || $imageRef == *:latest ]]; then
			errorOut 22 "Expected a versioned image reference in $imageIDFile."
		fi

		if [ ! -f "$archiveFile" ]; then
			errorOut 23 "Missing portable archive for $imageRef."
		fi
		if [ ! -s "$archiveFile" ]; then
			errorOut 24 "Empty portable archive for $imageRef."
		fi
		if [ ! -r "$archiveFile" ]; then
			errorOut 25 "Cannot read the portable archive for $imageRef."
		fi

		portableRefs+=("$imageRef")
		portableFiles+=("$archiveFile")
	done <"$imageIDFile"
fi

# Use a private sibling so that renames at cutover stay on one filesystem.
# Copy the application separately from the archives and deployment metadata.
_destinationDir=${_destinationDir%/}
if [[ $_destinationDir == / ||
	! $_destinationDir =~ ^/[[:alnum:]_./-]+$ ||
	/$_destinationDir/ == */../* ||
	/$_destinationDir/ == */./* ||
	$_destinationDir == *//* ||
	! $_dockerGroup =~ ^[[:alnum:]_.-]+$ ]]
then
	errorOut 19 "Expected a safe absolute path and Docker group."
fi

# Allow space for the stack, activation script, and compressed images
requiredKB=$(du -sk "$bundleDir" "$remoteScript" |
	awk '{sum += $1} END {print sum}')
for archiveFile in "${portableFiles[@]}"; do
	archiveKB=$(du -k "$archiveFile" | awk '{print $1}')
	requiredKB=$((requiredKB + archiveKB))
done

###
# Remove a verified temporary directory from the destination host.
#
# @param string $1 The user and host passed to SSH.
# @param string $2 The temporary directory allocated by prepareAndDeploy.
#
# @return integer 0 after cleanup or a warning.  The EXIT trap preserves
#                 the original deployment result.
##
function removeStagingDirectory() {
	local deployHost=$1
	local incomingDir=$2

	if ! silentSsh "$deployHost" "rm -rf -- \"$incomingDir\""; then
		logWarning "Remove staging directory ${incomingDir} manually."
	fi

	return 0
}

###
# Stage the validated files and activate the deployment on a single host.
#
# Keep the cleanup trap in a subshell.  The parent script has a separate
# EXIT trap for the local copy of the deployment.  Disconnect STDIN for
# all transfers and remote commands to preserve the caller's input.
#
# @param string $1 The user and host passed to SSH.
#
# @return integer One of:
#   0 on success.
#   6 if the destination cannot allocate the required space or directory.
#   7 if the project files could not be copied.
#   9 if a portable image could not be copied.
#   10 if the SSH command failed outside the reserved activation range.
#   20 if the returned directory did not match the expected path.
#   60 through 119 for failures reported by activate-deployment.sh.
##
function prepareAndDeploy() {
	local deployHost=$1
	local incomingDir randomSuffix imageIndex remoteArgs activationStatus

	(
		# Reserve a directory beside the target so the final rename is local
		set -e
		if ! incomingDir=$(silentSsh "$deployHost" "
			set -e
			mkdir -p '${_destinationDir%/*}/'
			availableKB=\$(df -Pk '${_destinationDir%/*}/' |
				awk 'END {print \$4}')
			test \"\$availableKB\" -ge '$requiredKB'
			mktemp -d '${_destinationDir}.incoming.XXXXXXXX'
		"); then
			logError "Cannot prepare the destination on ${deployHost}."
			return 6
		fi

		# Validate the exact path before allowing the EXIT trap to remove it
		randomSuffix=${incomingDir##*.}
		if [[ ! $randomSuffix =~ ^[[:alnum:]]{8}$ ||
			$incomingDir != "${_destinationDir}.incoming.${randomSuffix}" ]]
		then
			logError "Unexpected staging directory on ${deployHost}."
			return 20
		fi
		trap 'removeStagingDirectory "$deployHost" "$incomingDir"' EXIT

		# Keep the activation script beside the stack so it remains in
		# place when the stack moves during cutover or rollback.
		if ! scp -o StrictHostKeyChecking=no -r \
			"$virtualRootDir" "$remoteScript" "${deployHost}:${incomingDir}/"
		then
			logError "Cannot copy the project to ${deployHost}."
			return 7
		fi

		for imageIndex in "${!portableRefs[@]}"; do
			if ! scp -o StrictHostKeyChecking=no \
				"${portableFiles[imageIndex]}" \
				"${deployHost}:${incomingDir}/${imageIndex}.tar.bz"
			then
				logError "Cannot copy ${portableRefs[imageIndex]}."
				return 9
			fi
		done

		# Quote each validated argument for the remote shell.  A single
		# session holds the deployment lock through activation or rollback.
		printf -v remoteArgs ' %q' "$incomingDir" "$_destinationDir" \
			"$_dockerGroup" "$_deployStage" "$_startStack" "${portableRefs[@]}"

		# Read commands from a file.  Hooks that read STDIN must receive
		# EOF without consuming the rest of the activation script.
		if silentSsh "$deployHost" \
			"bash '${incomingDir}/activate-deployment.sh'${remoteArgs}"
		then
			return 0
		else
			activationStatus=$?
		fi

		# Forward the exact failure code when the remote helper reported it
		if (( activationStatus >= 60 && activationStatus <= 119 )); then
			return "$activationStatus"
		fi

		return 10
	) </dev/null
}

# Finish each deployment before preparing the next destination
for deployHost in "${_deployToHosts[@]}"; do
	logInfo "Preparing deployment to ${deployHost}..."
	prepareAndDeploy "${_deployAsUser}@$deployHost"
	deployStatus=$?
	if [ "$deployStatus" -ne 0 ]; then
		errorOut "$deployStatus" "Deployment failed on $deployHost."
	fi
done
