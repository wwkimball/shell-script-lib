#!/usr/bin/env bash
################################################################################
# Activate a prepared Docker Compose deployment on the destination host.
#
# compose-deploy.sh copies this script beside the staged stack and runs it
# over SSH with STDIN disconnected.  Keep the lock, image tags, and rollback
# state in the same session.  Prepare all images before stopping the running
# stack.  Keep the previous directory on success.
#
# @param string $1 The temporary directory containing the stack and images.
# @param string $2 The absolute destination directory.
# @param string $3 The group that owns the deployed files.
# @param string $4 The deployment stage passed to the project scripts.
# @param boolean $5 Whether to start and verify the new stack.
# @param string $@ Optional versioned references in archive order.  Omit
#                  them to pull the images selected by Docker Compose.
#
# MAINTENANCE NOTE:
# The caller reserves exit codes 60 through 119 for this script.  Only 85,
# 87, and 99 identify registry failures eligible for a retry by image copy.
# A rollback failure takes precedence over the original activation error.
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
# Stop on unhandled errors, including failures in a pipeline
set -eo pipefail

###
# Report an activation error and end the remote session.
#
# The remote helper runs independently of the project's logging library.
# Report errors directly on STDERR.
#
# @param integer $1 The failure code reserved for this operation.
# @param string $2 The diagnostic message.
#
# @return integer This function exits with the supplied status.  The EXIT
#                 trap handles rollback once the deployment lock is held.
##
function failDeployment() {
	local exitCode=$1
	local errorMessage=$2

	echo "ERROR:  ${errorMessage}" >&2
	exit "$exitCode"
}

# Validate the required argument count before reading positional parameters
if [ "$#" -lt 5 ]; then
	failDeployment 60 "Missing deployment arguments."
fi

# Constants
INCOMING_DIR=$1
TARGET_DIR=$2
DOCKER_GROUP=$3
DEPLOY_STAGE=$4
START_REQUESTED=$5
LOCK_DIR="${TARGET_DIR}.deploy-lock"
BACKUP_DIR="${TARGET_DIR}.$(date +%Y%m%d-%H%M%S).${INCOMING_DIR##*.}"
COMPOSE_FILE="${INCOMING_DIR}/stack/docker/docker-compose.yaml"
readonly INCOMING_DIR TARGET_DIR DOCKER_GROUP DEPLOY_STAGE START_REQUESTED \
	LOCK_DIR BACKUP_DIR COMPOSE_FILE
shift 5

# The recovery hook follows the staged stack if restoreDeployment moves it
_stagedStack="${INCOMING_DIR}/stack"

# The EXIT trap needs to know which operations completed.  Advance each flag
# only when the corresponding step has taken effect.
cutoverStarted=false
originalMoved=false
candidateInstalled=false
startAttempted=false
wasRunning=false

# recordDeploymentImage appends the tag, new ID, and previous ID at the same
# index in these arrays.  Rollback undoes only the tags actually changed.
declare -a _imageRefs=()
declare -a _candidateIDs=()
declare -a _previousIDs=()
changedCount=0

###
# Stop a stack from its own directory without changing the caller's directory.
#
# @param string $1 The directory containing the installed stack.
#
# @return integer 61 if the directory is inaccessible.  Otherwise, return
#                 the status of the project's stop command.
##
function stopStack() {
	local stackDir=$1

	# Keep the caller outside the stack directory.  It may move that
	# directory after shutdown or enter rollback if shutdown fails.
	(
		if ! cd "$stackDir"; then
			echo "ERROR:  Cannot enter ${stackDir} to stop the stack." >&2
			return 61
		fi

		# Older deployments may have only a Compose wrapper or a YAML file
		if [ -x ./stop.sh ]; then
			./stop.sh --stage "$DEPLOY_STAGE"
		elif [ -x ./compose.sh ]; then
			./compose.sh --stage "$DEPLOY_STAGE" stop
		else
			docker compose stop
		fi
	)
}

###
# Start a stack with the images already prepared on this host.
#
# @param string $1 The directory containing the installed stack.
#
# @return integer 62 if the directory is inaccessible.  Otherwise, return
#                 the status of the project's start command.
##
function startStack() {
	local stackDir=$1

	# Restore the caller's working directory even when startup fails
	# and the EXIT trap must move the rejected stack aside.
	(
		if ! cd "$stackDir"; then
			echo "ERROR:  Cannot enter ${stackDir} to start the stack." >&2
			return 62
		fi

		# A pull here could replace a verified image or a restored tag
		if [ -x ./start.sh ]; then
			DEPLOY_LOCAL_IMAGES_ONLY=true ./start.sh --stage "$DEPLOY_STAGE"
		else
			docker compose up -d --wait --no-build --pull never
		fi
	)
}

###
# Run an optional project script from the directory being deployed.
#
# @param string $1 The directory containing the project script.
# @param string $2 The name of the script to run.
#
# @return integer 63 if the directory is inaccessible, 0 if the script is
#                 absent, or the exit status of the script.
##
function runDeploymentHook() {
	local stackDir=$1
	local hookName=$2

	# A hook failure can start or interrupt rollback.  Isolate the
	# directory change so the caller can safely continue in either case.
	(
		if ! cd "$stackDir"; then
			echo "ERROR:  Cannot enter ${stackDir} to run ${hookName}." >&2
			return 63
		fi

		if [ -f "./${hookName}" ]; then
			"./${hookName}" "$DEPLOY_STAGE" \
				"${PWD}/docker/docker-compose.yaml" \
				"$TARGET_DIR" "$BACKUP_DIR"
		fi
	)
}

###
# Match each service's original image to its resolved registry digest.
#
# Compose may reorder services or expand a short Docker Hub image name.
# Query both documents by service name.  Use slash-separated YAML Paths
# so that dots in service names remain part of the name.
#
# @param string $1 The original Compose configuration in JSON format.
# @param string $2 The same configuration with resolved image digests.
#
# @return integer One of:
#   0 on success.
#   1 if the service names could not be read.
#   2 if a service name cannot be used as a literal path segment.
#   3 if the original image is missing.
#   4 if the resolved image is missing.
#   5 if either image reference or the digest is invalid.
# STDOUT:  Print the original reference and digest reference for each service.
# STDERR:  Report lookup and validation errors.
##
function getDeploymentImages() {
	local originalFile=$1
	local resolvedFile=$2
	local serviceNames serviceName imagePath imageRef resolvedRef
	local imageRepository imageDigest
	local servicePattern='^[a-zA-Z0-9._-]+$'
	local digestPattern='^sha256:[0-9a-f]{64}$'

	if ! serviceNames=$(yaml-get --nostdin --query='/services/*[name()]' \
		"$originalFile")
	then
		return 1
	fi

	while IFS= read -r serviceName; do
		if [[ ! $serviceName =~ $servicePattern ]]; then
			echo "ERROR:  Invalid Compose service name." >&2
			return 2
		fi

		# Use the same path even when two services share a repository
		imagePath="/services/${serviceName}/image"
		if ! imageRef=$(yaml-get --nostdin --query="$imagePath" \
			"$originalFile")
		then
			return 3
		fi

		if ! resolvedRef=$(yaml-get --nostdin --query="$imagePath" \
			"$resolvedFile")
		then
			return 4
		fi

		# Only the last path component can contain a tag.  Preserve the
		# registry port when forming the reference for docker pull.
		imageRepository=${resolvedRef%%@*}
		imageDigest=${resolvedRef#*@}
		if [[ ${imageRepository##*/} == *:* ]]; then
			imageRepository=${imageRepository%:*}
		fi

		if [[ -z $imageRef || $imageRef == *[[:space:]]* ||
			-z $imageRepository || $imageRepository == *[[:space:]]* ||
			$resolvedRef != *@* || ! $imageDigest =~ $digestPattern ]]
		then
			echo "ERROR:  Invalid image or digest for ${serviceName}." >&2
			return 5
		fi

		printf '%s\t%s@%s\n' "$imageRef" "$imageRepository" "$imageDigest"
	done <<<"$serviceNames"

	return 0
}

###
# Record the new and previous image IDs without changing the deployed tag.
#
# Append one entry to each of _imageRefs, _candidateIDs, and _previousIDs.
# The deployment loop and restoreDeployment share these arrays.
#
# @param string $1 The image reference used by the installed Compose file.
# @param string $2 The versioned image or digest prepared for deployment.
#
# @return integer 0 on success, 79 if inspection failed, or 80 if Docker
#                 returned no image ID.
##
function recordDeploymentImage() {
	local imageRef=$1
	local preparedRef=$2
	local imageID previousID

	if ! imageID=$(docker image inspect -f '{{.Id}}' "$preparedRef"); then
		echo "ERROR:  Cannot inspect ${preparedRef}." >&2
		return 79
	fi

	if [ -z "$imageID" ]; then
		echo "ERROR:  Docker returned no image ID for ${preparedRef}." >&2
		return 80
	fi

	# An empty previous ID tells rollback to remove a newly introduced tag
	if ! previousID=$(docker image inspect -f '{{.Id}}' "$imageRef" 2>/dev/null)
	then
		previousID=""
	fi

	_imageRefs+=("$imageRef")
	_candidateIDs+=("$imageID")
	_previousIDs+=("$previousID")

	return 0
}

###
# Restore the previous deployment after an unsuccessful cutover.
#
# Update _stagedStack when moving the failed deployment aside.  Restore
# changed tags in reverse order.  Give the project an opportunity to recover
# its data before restarting a previously running stack.
#
# @return integer One of:
#   0 on successful recovery.
#   100 if the new stack could not be stopped.
#   101 if the failed deployment could not be moved aside.
#   102 if the original directory could not be restored.
#   103 if a previous tag could not be restored.
#   104 if a new tag could not be removed.
#   105 if the project's recovery hook failed.
#   106 if the previous stack could not be restarted.
##
function restoreDeployment() {
	local imageIndex

	echo "Recovering ${TARGET_DIR}." >&2

	# Keep the rejected stack available for its recovery hook
	if $candidateInstalled; then
		if $startAttempted; then
			if ! stopStack "$TARGET_DIR"; then
				echo "ERROR:  Cannot stop the rejected stack." >&2
				return 100
			fi
		fi

		if ! mv "$TARGET_DIR" "${BACKUP_DIR}.failed"; then
			echo "ERROR:  Cannot move the rejected stack aside." >&2
			return 101
		fi
		_stagedStack="${BACKUP_DIR}.failed"
	fi

	# Restore the original directory before restoring its image tags
	if $originalMoved; then
		if ! mv "$BACKUP_DIR" "$TARGET_DIR"; then
			echo "ERROR:  Cannot restore the original directory." >&2
			return 102
		fi
	fi

	for ((imageIndex=changedCount-1; imageIndex>=0; imageIndex--)); do
		if [ -n "${_previousIDs[imageIndex]}" ]; then
			if ! docker image tag "${_previousIDs[imageIndex]}" \
				"${_imageRefs[imageIndex]}"
			then
				echo "ERROR:  Cannot restore ${_imageRefs[imageIndex]}." >&2
				return 103
			fi
		else
			if ! docker image rm "${_imageRefs[imageIndex]}"; then
				echo "ERROR:  Cannot remove ${_imageRefs[imageIndex]}." >&2
				return 104
			fi
		fi
	done

	# A failed data recovery must prevent automatic startup
	if ! runDeploymentHook "$_stagedStack" deploy-rollback.sh; then
		echo "ERROR:  The rollback hook failed." >&2
		return 105
	fi

	if $wasRunning; then
		if ! startStack "$TARGET_DIR"; then
			echo "ERROR:  Cannot restart the previous stack." >&2
			return 106
		fi
	fi

	return 0
}

###
# Recover an interrupted cutover and release the deployment lock.
#
# @param integer $1 The exit status captured by the EXIT trap.
#
# @return integer Preserve the original failure status.  Use 107 if the
#                 script exited successfully during an unfinished cutover.
#                 A rollback failure takes precedence.  Report both
#                 failures on STDERR.
##
function finishDeployment() {
	local exitStatus=$1

	# Prevent a second invocation while recovering the original deployment
	trap - EXIT HUP INT TERM
	if $cutoverStarted; then
		# An incomplete cutover requires rollback even on a zero exit
		if [ "$exitStatus" -eq 0 ]; then
			exitStatus=107
		fi

		echo "ERROR:  Activation failed with status ${exitStatus}." >&2
		if restoreDeployment; then
			echo "Rollback completed for ${TARGET_DIR}." >&2
		else
			exitStatus=$?
			echo "ERROR:  Rollback failed with status ${exitStatus}." >&2
			echo "Check ${TARGET_DIR} and ${BACKUP_DIR}." >&2
		fi
	fi

	if ! rmdir "$LOCK_DIR"; then
		echo "WARNING:  Check deployment lock ${LOCK_DIR}." >&2
	fi

	exit "$exitStatus"
}

# Acquire this deployment's lock before installing the cleanup trap
if ! mkdir "$LOCK_DIR"; then
	failDeployment 64 "Cannot acquire the deployment lock at ${LOCK_DIR}."
fi

trap 'finishDeployment "$?"' EXIT
trap 'failDeployment 65 "Lost the deployment session."' HUP
trap 'failDeployment 66 "Deployment interrupted."' INT
trap 'failDeployment 67 "Deployment terminated."' TERM

# Check the paths before changing files on the destination
if [ -e "$BACKUP_DIR" ]; then
	failDeployment 68 "The backup directory already exists at ${BACKUP_DIR}."
fi
if [ -L "$TARGET_DIR" ]; then
	failDeployment 69 "The target directory is a symbolic link."
fi

# Apply the deployment group and permissions to the staged files
if ! chgrp -R "$DOCKER_GROUP" "$_stagedStack"; then
	failDeployment 70 "Cannot assign the deployment to group ${DOCKER_GROUP}."
fi
if ! find "$_stagedStack" -type d -exec chmod 0770 {} +; then
	failDeployment 71 "Cannot set directory permissions."
fi
if ! find "$_stagedStack" -type f -exec chmod 0660 {} +; then
	failDeployment 72 "Cannot set file permissions."
fi
if ! find "$_stagedStack" -type f -name '*.sh' -exec chmod 0770 {} +; then
	failDeployment 73 "Cannot set shell script permissions."
fi

# Check both project entry points and the baked Compose configuration
if [ ! -x "${_stagedStack}/start.sh" ]; then
	failDeployment 74 "The new stack requires an executable start.sh."
fi
if [ ! -x "${_stagedStack}/stop.sh" ]; then
	failDeployment 75 "The new stack requires an executable stop.sh."
fi
if ! docker compose -f "$COMPOSE_FILE" config --quiet; then
	failDeployment 76 "The staged Compose configuration is invalid."
fi

# Identify the image references used when the stack starts
if ! composeImages=$(docker compose -f "$COMPOSE_FILE" config --images); then
	failDeployment 77 "Cannot list the Compose images."
fi
if [ -z "$composeImages" ]; then
	failDeployment 78 "The Compose configuration lists no images."
fi

# Load portable images in the same order as the supplied references
if [ $# -gt 0 ]; then
	archiveIndex=0

	for imageRef in "$@"; do
		imageRepository=${imageRef%:*}
		if grep -Fxq -- "${imageRepository}:latest" <<<"$composeImages" ||
			grep -Fxq -- "$imageRepository" <<<"$composeImages"
		then
			targetRef="${imageRepository}:latest"
		elif grep -Fxq -- "$imageRef" <<<"$composeImages"; then
			targetRef=$imageRef
		else
			failDeployment 97 "No matching Compose image for ${imageRef}."
		fi

		# Verify that the archive contains exactly the requested release
		archiveFile="${INCOMING_DIR}/${archiveIndex}.tar.bz"
		if ! loadOutput=$(docker image load -i "$archiveFile"); then
			failDeployment 81 "Cannot load ${archiveFile}."
		fi

		if ! loadedRef=$(printf '%s\n' "$loadOutput" |
			sed -n 's/^Loaded image: //p')
		then
			failDeployment 82 "Cannot read the loaded image name."
		fi
		if [ "$loadedRef" != "$imageRef" ]; then
			failDeployment 98 "Unexpected archive for ${imageRef}."
		fi

		recordDeploymentImage "$targetRef" "$imageRef"
		archiveIndex=$((archiveIndex + 1))
	done

	# Ensure that dependencies outside the portable set are available
	while IFS= read -r imageRef; do
		for targetRef in "${_imageRefs[@]}"; do
			if [[ $imageRef == "$targetRef" ||
				${imageRef}:latest == "$targetRef" ]]
			then
				# This image is already in the deployment plan
				continue 2
			fi
		done

		if ! docker image inspect "$imageRef" >/dev/null 2>&1; then
			if ! docker pull "$imageRef"; then
				failDeployment 83 "Cannot pull the dependency ${imageRef}."
			fi
		fi
	done <<<"$composeImages"
else
	# Some Compose versions skip digest resolution with --images.  Keep
	# both full configurations inside the private staging directory.
	originalFile="${INCOMING_DIR}/original.json"
	resolvedFile="${INCOMING_DIR}/resolved.json"
	if ! docker compose -f "$COMPOSE_FILE" config --format json \
		>"$originalFile"
	then
		failDeployment 84 "Cannot read the Compose configuration."
	fi

	if ! docker compose -f "$COMPOSE_FILE" config --resolve-image-digests \
		--format json >"$resolvedFile"
	then
		failDeployment 85 "Cannot resolve the Compose image digests."
	fi

	# Validate every service before attempting the first pull
	if ! pullPlan=$(getDeploymentImages "$originalFile" "$resolvedFile"); then
		failDeployment 99 "Cannot match Compose services to image digests."
	fi

	if [ -z "$pullPlan" ]; then
		failDeployment 86 "The list of images to pull is empty."
	fi

	# Pull every digest before changing any local tags
	while IFS=$'\t' read -r imageRef digestRef; do
		if ! docker pull "$digestRef"; then
			failDeployment 87 "Cannot pull ${digestRef}."
		fi
		if [[ $imageRef != *@* ]]; then
			recordDeploymentImage "$imageRef" "$digestRef"
		fi
	done <<<"$pullPlan"
fi

# Remember whether rollback should restart the original stack
if [ -d "$TARGET_DIR" ]; then
	if [ -f "${TARGET_DIR}/docker/docker-compose.yaml" ]; then
		if ! activeContainers=$(docker compose \
			-f "${TARGET_DIR}/docker/docker-compose.yaml" ps -q)
		then
			failDeployment 88 "Cannot check the installed stack."
		fi
	else
		if ! activeContainers=$(cd "$TARGET_DIR" && docker compose ps -q); then
			failDeployment 89 "Cannot check the original Compose project."
		fi
	fi

	if [ -n "$activeContainers" ]; then
		wasRunning=true
	fi
fi

# Allow the project to veto the cutover before stopping any service
if ! runDeploymentHook "$_stagedStack" deploy-pre-cutover.sh; then
	failDeployment 90 "The pre-cutover hook failed."
fi

# Enable rollback immediately before the first disruptive operation
cutoverStarted=true
if [ -d "$TARGET_DIR" ]; then
	if ! stopStack "$TARGET_DIR"; then
		failDeployment 91 "Cannot stop the installed stack."
	fi

	if ! mv "$TARGET_DIR" "$BACKUP_DIR"; then
		failDeployment 92 "Cannot move the installed stack to ${BACKUP_DIR}."
	fi
	originalMoved=true
fi

# Install the prepared directory and the exact images inspected earlier
if ! mv "$_stagedStack" "$TARGET_DIR"; then
	failDeployment 93 "Cannot install the staged stack."
fi
candidateInstalled=true

for imageIndex in "${!_imageRefs[@]}"; do
	if ! docker image tag "${_candidateIDs[imageIndex]}" \
		"${_imageRefs[imageIndex]}"
	then
		failDeployment 94 "Cannot update ${_imageRefs[imageIndex]}."
	fi
	changedCount=$((imageIndex + 1))
done

# Verify the new stack only when startup was requested
if $START_REQUESTED; then
	startAttempted=true
	if ! startStack "$TARGET_DIR"; then
		failDeployment 95 "Cannot start the new stack."
	fi

	if ! runDeploymentHook "$TARGET_DIR" deploy-verify.sh; then
		failDeployment 96 "The deployment verification hook failed."
	fi
fi

# The EXIT trap can now release the lock without restoring the old stack
cutoverStarted=false
echo "Deployment complete on ${TARGET_DIR}."
