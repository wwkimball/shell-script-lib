# Adding Docker Support to Your Project

This README illustrates how to add Docker Compose support to any other project
that is built in Linux-based environments.

## Requirements

To use this project, you must be developing in a Linux-based environment with
Bash 4.2 or newer installed (you don't have to use Bash as your shell but Bash
must be installed).  This includes any flavor of Linux, MacOS, and Windows
running [WSL](https://learn.microsoft.com/en-us/windows/wsl/install).

Because Docker Compose uses [YAML](https://yaml.org/) files, you must install
[yamlpath](https://github.com/wwkimball/yamlpath?tab=readme-ov-file#installing)
in order to use the shell scripts recommended by this project to build and
deploy your project.

## Recommended Project Layout

At your project root, use this directory structure:

```text
VERSION      # The SemVer (semantic version) number of your built Docker images
deploy.d/
  files-to-deploy-verbatim-with-your-Docker-images
docker/
  docker-compose.yaml
  .env
  secrets/
    one-file-per-secret-for-compose.txt
  your-service-name/
    Dockerfile
lib/          # git submodule containing the shared shell helpers
build.sh
compose.sh
deploy.sh
start.sh
stop.sh
```

When your stack defines more than one service, add a uniquely-named subdirectory
under `./docker/` for each in addition to `your-service-name`.

## Quick setup checklist

1. Add or update your `.gitignore` file to exclude secrets and build artifacts.

2. Add the shell script helper submodule at `./lib/`.

3. Create a top-level `VERSION` file containing a single version string
   (for example `0.1.0`).

4. Add a top-level `./docker/` directory.

5. Add `./docker/.env` with only the variables Docker Compose requires.

6. Add the wrapper scripts shown below at the repository root and make
   them executable (for example: `chmod +x *.sh`).

7. Should you have additional scripts or other static content that must be
   deployed with your Docker image, create top-level directory, `./deploy.d/`
   and add your deployment files to it.  Any directory structure you create
   within this directory will be published as-is.

## Your .gitignore File

This project creates build artifacts, supports local-only files, and supports
secrets that must never be added to source code repositories.  As such, you must
have a `.gitignore` file in the top-most directory of your project with at least
the following content:

```text
# Log files
*.log

# Exported Docker volumes (for development, only)
/volumes

# Portable Docker image files
docker/images/

# Docker configuration files with unencrypted secrets
.env*
docker/secrets/

# Baked Docker Compose configuration files
*.baked.yaml

# Docker Compose configuration files for private Lab environments
docker/docker-compose.lab.yaml
```

This is a minimal file.  It should contain other skeleton masks for media files,
other secrets like TLS certificates, thumbnail files, and so on.

## Adding the Standard Shell Script submodule

Add the shared shell helper library as a submodule (example) at the top-level
directory of your project, usually in the `./lib/` directory.  These commands
should be used:

```bash
git submodule add -b master git@github.com:wwkimball/shell-script-lib.git lib
git submodule update --init --recursive
```

**IMPORTANT**:  If you clone this project anywhere other than to `./lib/`, be
sure to set the `STD_SHELL_LIB` environment variable of your shell to the fully-
qualified path to wherever you actually cloned it to!  Failing this may cause
components of the library -- and the recommended sample scripts below -- to
fail as they try to import each other.

You should then immediately commit and push your repository because adding any
submodule makes a change to the `.gitmodules` file (and adds the commit hash a
 `./lib/`) that you need to preserve.

If you use a different host or fork, replace the URL above accordingly.  If you
would prefer to pin the submodule to a stable release, replace `master` after
the `-b` option to the precise `release/*` version you require.  Note that this
is a strong recommendation since `master` will change over time, possibly in
breaking ways.

## Image Versioning

The `VERSION` file contains the base version number, usually in
[SemVer](https://semver.org/) format (`MAJOR.MINOR.PATCH`).  The shell script
library will automatically append a sequential `-BUILD` to your version number.
This ensures that every image you build will have a unique version number no
matter how many times you build it.  This build number is internally tracked by
the library to the value in `VERSION`, so it will always be `-1` for each unique
base version and switching back to a previous version number will resume that
version's sequenced build number.  This build number suffix is SemVer-compliant.

You can control in what directory this versioning data is stored by setting the
`VERSION_DATA_DIR` environment variable.  This enables you to backup the
data directory.

The complete version number is exported to Docker as the `VERSION` environment
variable.

## Docker Compose Configuration File Template

Replace `your-stack-name` with the real, unique name of your Docker Compose
stack.  Be careful that this value is truly unique.  When it is shared with any
other Docker Compose stack running on the target host, the two stacks **will**
interfere with one another such that when one goes up, the other will go down,
and vice-versa.  Also, replace `your-service-name` with the real service name.
This name must be unique only within the same stack.  The `build` block should
reference the per-service directory structure (containing the target
`Dockerfile` and any image-specific configuration files) under `./docker/`.

```yaml
name: your-stack-name

services:
  your-service-name:
    image: ${DOCKER_REGISTRY_SOCKET}/${DOCKER_REGISTRY_REPOSITORY}/your-service-name:${VERSION:-latest}
    container_name: your-service-name
    build:
      context: ../
      dockerfile: ./docker/your-service-name/Dockerfile
    restart: unless-stopped
    logging:
      options:
        max-size: "5m"
        max-file: "3"
```

Notes:

1. **ALWAYS** have a `logging` section.  Without it, the `STDOUT` and
   `STDERR` output of your image will force Docker to create permanent log files
   that grow *unbounded* on the host.  This inevitably consumes 100% of the
   host's storage, causing fatal errors that take down the host or its ability
   to run Docker containers.
2. You *should* also have a `healthcheck` section so that the host can attempt
   to remediate or report issues with your running containers.

### Override for Deployment Stage

When your project needs a different stack configuration based on a target
deployment stage (development, lab, qa, staging, or production), create an
additional Docker Compose configuration named for it using this naming template:

`docker-compose.stage-name.yaml`

WHERE:

* `stage-name` is the lower-case name of the target deployment stage.

This is especially useful when you need a local service for your development
environment (like a database server) that is otherwise external to the stack for
your staging and/or production environments.  It is also necessary when other
environments utilize permanent assets like NAS resources that are not available
during development.

## Example Dockerfile (place under `./docker/your-service-name/Dockerfile`)

Adjust the base image and build/runtime steps for your application.

```dockerfile
FROM your-base-image:version

# Set working directory
WORKDIR /app

# Copy application files; note that Docker will be running commands from the
# top-level directory of the project, NOT from the ./docker/your-service-name
# directory.
COPY ./your-project-source/ .

# Install dependencies and configure the image
RUN your-install-command

# Expose ports (if any)
EXPOSE your-port

# Expose volumes (if any)
VOLUME ["/app/data"]

# Start commands (the ENTRYPOINT is optional)
ENTRYPOINT ["your-entrypoint-script"]
CMD ["your-start-command-passed-to-your-entrypoint-script"]
```

## Environment Variable Files

This template provides for a seperation between configuration for Docker itself
and your application.  Base configuration for Docker should be kept in the
`./docker/.env` file whereas application-specific configuration should be kept
in `./docker/.env.your-service-name`.  Specialized files for deployment stages
(development, lab, qa, staging, and production) are also supported, like
`./docker/.env.staging`, `./docker/.env.your-service-name.production`, and so
on.

### docker/.env example

Do not store application config in this file; this file is used by Docker
Compose to set variables it needs to build and deploy your project.  When you
create a variable in the base `docker-compose.yaml` file, it must be defined in
this `.env` file (except for `VERSION` which is discussed above).

```env
DOCKER_REGISTRY_SOCKET=registry.example.com
DOCKER_REGISTRY_USERNAME=myuser
```

Deployment stage specific, general environment variables can also be defined in
override files like `.env.development`, `.env.staging`, and so on.  These are
read in a heirarchical fashion with values in deployment stage specific files
overriding the value of same-named variables in `.env`.

Your application's environment variables should be defined in other variable
files like `.env.your-service-name`.  Deployment stage specific files are
supported, like `.env.your-service-name.development`,
`.env.your-service-name.production`, and so on.  The same heirarchical
precedence order exists for these files as with the general `.env` and its
deployment stage specific override files.

### Environment Variable Naming

Environment variable names defined in all `.env*` files must be valid for use
with shell scripts.  This is strictly enforced.

Some parts of the standard shell script library support environment variable
disambiguation.  For these cases, you can define an ambiguous variable like
`MY_VARIABLE` with deployment stage specific override variables,
`MY_VARIABLE_STAGING`, `MY_VARIABLE_PRODUCTION`, and so on.  The library will
disambiguate `MY_VARIABLE` at run-time, overriding the value of the variable
with that of the one whose name ends with and underscore (`_`) followed by the
current value of `DEPLOYMENT_STAGE`.  This is a convenience for CI systems which
are responsible for deployment to multiple deployment stages.

## Helper Scripts

Provide small wrapper scripts at the repository root that source the shared
`lib` helpers and then `exec` the Docker helper scripts in `lib/docker/`.

Example `build.sh`:

```bash
#!/usr/bin/env bash
################################################################################
# Build Docker image(s) for this project using the standard shell script
# library.
#
# Pass a `--help` flag to this script to get comprehensive documentation.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
DOCKER_HELPER_DIRECTORY="${LIB_DIRECTORY}/docker"
readonly MY_DIRECTORY LIB_DIRECTORY DOCKER_HELPER_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Pass control to the docker helper script
exec "${DOCKER_HELPER_DIRECTORY}/compose-build.sh" "$@"
```

Example `compose.sh`:

```bash
#!/usr/bin/env bash
################################################################################
# Run an arbitrary command against the stack using the standard shell script
# library.
#
# Pass a `--help` flag to this script to get comprehensive documentation.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
DOCKER_HELPER_DIRECTORY="${LIB_DIRECTORY}/docker"
readonly MY_DIRECTORY LIB_DIRECTORY DOCKER_HELPER_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Pass control to the docker helper script
exec "${DOCKER_HELPER_DIRECTORY}/compose-command.sh" "$@"
```

Example `deploy.sh`:

```bash
#!/usr/bin/env bash
################################################################################
# Deploy any Docker image(s) for this project to remote hosts using the standard
# shell script library.
#
# Pass a `--help` flag to this script to get comprehensive documentation.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
DOCKER_HELPER_DIRECTORY="${LIB_DIRECTORY}/docker"
readonly MY_DIRECTORY LIB_DIRECTORY DOCKER_HELPER_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Pass control to the docker helper script
exec "${DOCKER_HELPER_DIRECTORY}/compose-deploy.sh" "$@"
```

Example `start.sh`:

```bash
#!/usr/bin/env bash
################################################################################
# Start the stack using the standard shell script library.
#
# Pass a `--help` flag to this script to get comprehensive documentation.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
DOCKER_HELPER_DIRECTORY="${LIB_DIRECTORY}/docker"
readonly MY_DIRECTORY LIB_DIRECTORY DOCKER_HELPER_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Pass control to the docker helper script
exec "${DOCKER_HELPER_DIRECTORY}/compose-start.sh" "$@"
```

Example `stop.sh`:

```bash
#!/usr/bin/env bash
################################################################################
# Stop the stack using the standard shell script library.
#
# Pass a `--help` flag to this script to get comprehensive documentation.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
DOCKER_HELPER_DIRECTORY="${LIB_DIRECTORY}/docker"
readonly MY_DIRECTORY LIB_DIRECTORY DOCKER_HELPER_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Pass control to the docker helper script
exec "${DOCKER_HELPER_DIRECTORY}/compose-stop.sh" "$@"
```

## Quick Usage

Remember that you can pass `--help` to any of these scripts to get detailed
documentation, enabling more advanced use-cases.

* Build images for development (the default):  `./build.sh`
* Rebuild and start the development stack while preserving its volumes:
  `./build.sh --clean --start`
* Seperately "up" the stack:  `./start.sh`
* Check logs:  `./compose.sh logs`
* Read and follow the logs:  `./compose.sh logs -f`
* "Down" the stack (preserve artifacts):  `./stop.sh`
* Remove the stack and its images while preserving volumes:  `./stop.sh --clean`
* Deploy the stack without using Docker Hub or any private image repository:
  `./deploy.sh host-1 host-2 host-N`

## Build and Deployment Lifecycle

**Cleanup behavior has changed.**  Previously, `build.sh --clean` removed
volumes, and `stop.sh --destroy-volumes` implied `--clean`.  After updating
your project's library reference, **both scripts require both options to
remove Compose volumes**.  This is a deliberate change to better protect
important volumes from accidental destruction (i.e.:  databases).

* `--clean` (`-c`) removes the stack and its images while preserving volumes.
* `--destroy-volumes` (`-y`) alone produces a warning.  The script ignores
  that option and proceeds with the usual build or stop.
* `--clean --destroy-volumes` (`-c -y`) also removes the project's named
  volumes and attached anonymous volumes.  **This can erase database
  contents.**  Compose leaves external volumes and bind mounts intact.

You can specify the options in either order.  Before requesting volume removal,
check whether another stage or container uses the same volume by name.

`--retain-images N` controls how many numbered releases the build host
keeps per image name.  The minimum and default are both 1.  The current
release always counts, so `--retain-images 2` also keeps the previous
release.

**Compatibility change.**  Service hooks now start with `errexit` enabled.
An unhandled failure such as a failed smoke test stops the hook before a
later successful command can mask the error.  Handle expected failures with
`if` or `||`.  A hook can use `set +e` to opt out and `set -e` to resume.
The build does not enable `pipefail`, so you still need to check intermediate
pipeline commands separately when their failures matter.

```sh
# build-post-api.sh
./tests/smoke.sh
echo "Smoke tests passed."
```

The following is not new but it has been poorly documented in past releases.

If the hook returns a nonzero status, the build exits with status 13 before
tagging the image as `latest`, pushing it, or exporting it.  The build may
already have pushed images for earlier services.  Tools installed in the
test container do not change the image.  Bind mounts keep their read-only
setting.  Writes to writable mounts persist on the host.

* A successful test removes its container.  A failed development test leaves
  its stopped container for inspection.  The build prints the container name and
  the `docker logs`, `docker diff`, and `docker rm --volumes` commands.  A
  retained container can contain sensitive environment and test data, so be sure
  you clean these up as soon as you're done with troubleshooting issues!  If you
  forget, the next build will destroy them for you.
* The next development build of that service removes earlier stopped test
  containers and their anonymous volumes before building.
  The Docker label key uses the project directory name followed by
  `.development-hook`.  For example, a project directory named `docker-sample`
  yields `docker-sample.development-hook`.  The build replaces characters other
  than letters, digits, dots, underscores, and hyphens with hyphens.  The
  label value is the full hook path, so cleanup can distinguish services
  and project directories with the same name even after you delete the hook.
* In every other stage, hook output goes to the build log, and Docker's
  `--rm` removes test containers on both success and failure.
* The project-wide `build-post.sh` runs on the builder after the service
  loop.  It is independent of the per-service hooks.

### Remote Preparation and Rotation

**This behavior has changed.** Each destination stages deployment to a private
temporary sibling of the absolute deployment directory.  Use simple directory
names with letters, digits, dots, underscores, and hyphens.  The staging space
check covers the bundle.  Docker also needs space for expanded images.  The
remote helper validates Compose and loads or pulls images before stopping any
stack.  A directory lock serializes activation.  One target completes before the
next begins.  Without `--start`, the new deployment is installed but still left
stopped, as before.

The existing local `deploy-pre.sh` hook is unchanged.  However, three new
optional scripts in the project root can run on the target from the candidate
directory.  Each receives the stage, the baked Compose file path, the live
directory, and the timestamped backup path.  The deployment script allocates
the backup path before rotating with the previous directory.  The new optional
deployment hook scripts include:

* `deploy-pre-cutover.sh` runs after preparation and can veto shutdown.
* `deploy-verify.sh` runs after startup if you requested `--start`.  A failure
  initiates automatic rollback.
* `deploy-rollback.sh` runs from the rejected candidate after the prior
  directory and tags are restored.  Return nonzero to prevent automatic
  restart, such as when application data requires manual recovery.

After a failed cutover, the helper attempts to stop the candidate, restore
the old files and tags, and restart a previously running stack.  Review the
timestamped directories, including any failed candidate.  Application data
and schema migrations need their own recovery plan.  A host failure or an
unrecoverable rollback can require manual intervention.  Check for an active
deployment before clearing a leftover lock.

On a shared Docker host, a build or pull can move a tag such as `latest`
before deployment starts.  Rollback can only restore the tag values that
the helper recorded during preparation.  Keep the previous image available
by digest or a separate release tag if you need to restore that exact image.

## Testing

Run `bash docker/tests/portable-images.sh` from the library root.  The tests
simulate Docker, SSH, and SCP.  They require local installations of YAML
Path, Python 3, and bzip2.

## Advanced Topics

1. When using Docker Secrets, deployment requires an additional script to help
   repair the secret file paths which Docker Compose will corrupt during the
   build.  Create an additional shell script in the top-level directory of your
   project:  `deploy-pre.sh`

```bash
#!/bin/bash
################################################################################
# Fix broken secrets because `docker compose config` output hard-codes their
# paths to the source machine's directory structure, which is non-portable.
################################################################################
# Constants
MY_DIRECTORY="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
LIB_DIRECTORY="${STD_SHELL_LIB:-"${MY_DIRECTORY}/lib"}"
readonly MY_DIRECTORY LIB_DIRECTORY

# Import the shell helpers
if ! source "${LIB_DIRECTORY}/shell-helpers.sh"; then
    echo "ERROR:  Failed to import shell helpers!" >&2
    exit 2
fi

# Accept command-line arguments
_deploymentStage=${1:?"ERROR:  DEPLOYMENT_STAGE must be the first command-line argument!"}
_bakedComposeFile=${2:?"ERROR:  DOCKER_COMPOSE_FILE must be the second command-line argument!"}

# Write the original secrets to the baked Docker Compose file
yaml-merge \
        --nostdin \
        --array unique \
        docker/docker-compose.yaml \
        docker/docker-compose.${_deploymentStage}.yaml \
    | yaml-get --query=/secrets \
    | yaml-merge \
        --overwrite "$_bakedComposeFile" \
        --mergeat /secrets \
        --nostdin \
        "$_bakedComposeFile" \
        -
```
