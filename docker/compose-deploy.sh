#!/usr/bin/env bash
###############################################################################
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
#
# Copyright 2021, 2024, 2025 William W. Kimball, Jr., MBA, MSIS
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
###############################################################################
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
imageListFile="${_imagesDirectory}/LAST-SAVED-IMAGE-IDS.txt"
if $_deployPortable; then
	if [ ! -f "$imageListFile" ]; then
		logWarning "Image deployment requested, but no portable image list found at ${imageListFile}.  To suppress this warning, disable portable deployment or build the image(s) to ${_imagesDirectory}." >&2
		_deployPortable=false
	fi
fi

# Build a temporary filesystem to hold the Docker Compose file and other files
virtualRootDir=$(mktemp -d)
virtualLibDir="${virtualRootDir}/lib"
virtualDockerDir="${virtualRootDir}/docker"
mkdir -p "$virtualDockerDir"
trap "rm -rf ${virtualRootDir}" EXIT
cp "${PROJECT_DIRECTORY}"/compose.sh "${virtualRootDir}/" 2>/dev/null
cp "${PROJECT_DIRECTORY}"/{start,start-*}.sh "${virtualRootDir}/" 2>/dev/null
cp "${PROJECT_DIRECTORY}"/{stop,stop-*}.sh "${virtualRootDir}/" 2>/dev/null
cp -r "${PROJECT_DIRECTORY}"/lib "${virtualLibDir}/"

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
	cp -r "${deployOverlayDir}"/* "${virtualRootDir}/"
fi

# Remove all Git tracking files from the virtual filesystem
find "${virtualRootDir}" -name '.git*' -exec rm -rf {} \;

# Deploy to each host
for deployToHost in "${_deployToHosts[@]}"; do
	deployToHost="${_deployAsUser}@${deployToHost}"
	logInfo "Deploying to ${deployToHost}..."

	# Ensure the destination directory exists and is owned by the Docker group
	logLine "Ensuring the remote deployment directory exists..."
	silentSsh "${deployToHost}" <<-EOC
		if [ -d "${_destinationDir}" ]; then
			cd "$_destinationDir"
			# Stop the Docker Compose stack, preserving the volumes
			if [ -f "${_destinationDir}/stop.sh" ]; then
				"${_destinationDir}"/stop.sh --stage ${_deployStage}
			elif [ -f "${_destinationDir}/compose.sh" ]; then
				"${_destinationDir}"/compose.sh \
					--stage ${_deployStage} \
					down --remove-orphans --rmi all
			elif [ -f "${_destinationDir}/docker-compose.yaml" ]; then
				# Stop and delete the stack except for its volume(s)
				docker compose -f "${_destinationDir}/docker-compose.yaml" \
					down --remove-orphans --rmi all
			else
				docker compose \
					down --remove-orphans --rmi all
			fi
			if [ 0 -ne \$? ]; then
				echo "ERROR:  Unable to stop the stack!  Please stop it and destroy or move ${_destinationDir}." >&2
				exit 127
			fi
			# Preserve the old directory by adding a datetime stamp suffix
			if ! mv "${_destinationDir}" "${_destinationDir}.\$(date +%Y%m%d-%H%M%S.%N)"
			then
				echo "ERROR:  Failed to backup ${_destinationDir} on ${deployToHost}!" >&2
				exit 1
			fi
		fi
		mkdir -p "${_destinationDir}" && \
			chgrp ${_dockerGroup} "${_destinationDir}" && \
			chmod 0770 "${_destinationDir}"
		exit \$?
EOC
	if [ 0 -ne $? ]; then
		errorOut 6 "Deployment to ${_destinationDir} failed on ${deployToHost}!" >&2
	fi

	# Copy the virtual filesystem to the remote host
	logLine "Copying files to ${deployToHost}..."
	scp -o StrictHostKeyChecking=no -r "$virtualRootDir"/* "${deployToHost}":${_destinationDir}/
	if [ 0 -ne $? ]; then
		errorOut 7 "Failed to copy source files to ${deployToHost}:${_destinationDir}" >&2
	fi

	# Fix permissions on the new files and optionally start the service stack
	logLine "Fixing permissions on ${deployToHost}:${_destinationDir}..."
	silentSsh "${deployToHost}" <<-EOC
		chgrp -R ${_dockerGroup} "${_destinationDir}" && \
			find "${_destinationDir}" -type d -exec chmod 0770 {} \; && \
			find "${_destinationDir}" -type f -exec chmod 0660 {} \; && \
			find "${_destinationDir}" -type f -name '*.sh' -exec chmod 0770 {} \;
		if [ 0 -ne \$? ]; then
			exit 1
		fi
EOC
	if [ 0 -ne $? ]; then
		errorOut 8 "Failed to fix permissions on ${deployToHost}:${_destinationDir}!"
	fi

	# Optionally deploy the Docker image via portable image files
	if $_deployPortable; then
		# Copy each portable archive and tag the image loaded on the target
		while IFS=$'\t' read -r imageRef imageFile; do
			imageName=${imageRef%:*}
			shortFileName=$(basename "$imageFile")
			destinationFile="${_destinationDir}/${shortFileName}"

			logLine "Copying portable image ${imageFile} to ${deployToHost}..."
			if ! scp -o StrictHostKeyChecking=no "$imageFile" "${deployToHost}:${destinationFile}"; then
				errorOut 9 "Failed to copy ${imageFile} to ${deployToHost}!"
			fi

			printf -v remoteArchive '%q' "$destinationFile"
			printf -v remoteExpectedRef '%q' "$imageRef"
			printf -v remoteLatestRef '%q' "${imageName}:latest"
			logLine "Registering ${imageRef} on ${deployToHost}..."
			if ! silentSsh "${deployToHost}" <<-EOR
				archiveFile=${remoteArchive}
				expectedRef=${remoteExpectedRef}
				latestRef=${remoteLatestRef}
				trap 'rm -f -- "\$archiveFile"' EXIT

				if ! loadOutput=\$(docker image load -i "\$archiveFile"); then
					printf '%s\n' "\$loadOutput"
					exit 1
				fi
				printf '%s\n' "\$loadOutput"

				# The archive contains one versioned tag, possibly registry-qualified.
				loadedRef=\$(printf '%s\n' "\$loadOutput" | sed -n 's/^Loaded image: //p')
				if [ "\${loadedRef##*/}" != "\$expectedRef" ] ||
					[ "\$(printf '%s\n' "\$loadedRef" | wc -l)" -ne 1 ]; then
					echo "ERROR:  Expected one loaded image matching \$expectedRef." >&2
					exit 1
				fi
				docker image tag "\$loadedRef" "\$latestRef"
			EOR
			then
				errorOut 9 "Failed to register ${destinationFile} on ${deployToHost}!"
			fi
		done <"$imageListFile"
	else
		# Pull the image from the Docker Registry
		logLine "Pulling the image from the Docker Registry on ${deployToHost}..."
		silentSsh "${deployToHost}" <<-EOS
			cd "${_destinationDir}"
			./compose.sh --stage ${_deployStage} pull
			exit \$?
EOS
		if [ 0 -ne $? ]; then
			errorOut 9 "Failed to pull the image from the Docker Registry on ${deployToHost}!" >&2
		fi
	fi

	# Optionally start the service stack
	if ! $_startStack; then
		logInfo "The service stack on ${deployToHost} WILL NOT be started; use --start if you want it started automatically during deployment."
		continue
	fi

	logLine "Starting the service stack on ${deployToHost}..."
	silentSsh "${deployToHost}" <<-EOC
		cd "${_destinationDir}"
		./start.sh --stage ${_deployStage}
		exit \$?
EOC
	if [ 0 -ne $? ]; then
		errorOut 10 "Failed to start the service stack on ${deployToHost}:${_destinationDir}!"
	fi
done
