# This script builds the Docker image and compiles the code.
set -e # Exit on error

echo "--- Building code for ${COMMIT_SHA:0:7} ---"
# BUILD_DIR must be outside PROJECT_DIR to avoid recursive Docker build context
BUILD_DIR="${BUILD_DIR:-/tmp/crate-build-${COMMIT_SHA:0:7}}"
mkdir -p "${BUILD_DIR}"

MAX_CPU="${MAX_CPU:-$(getconf _NPROCESSORS_ONLN 2>/dev/null || nproc 2>/dev/null || echo 1)}"
# Crate full build is memory-heavy; default to single-thread to avoid OOM kills
# in nested Docker environments (macOS Docker Desktop especially).
MAVEN_THREADS="${MAVEN_THREADS:-1}"
ACTIVE_CPU="${ACTIVE_CPU:-${MAVEN_THREADS}}"

echo "CPU detected: ${MAX_CPU}"
echo "Maven threads: ${MAVEN_THREADS}"
echo "ActiveProcessorCount: ${ACTIVE_CPU}"

echo "--- Changing directory to ${PROJECT_DIR} ---"
cd "${PROJECT_DIR}"

# When running inside an outer Docker container but using host Docker daemon,
# bind mounts for inner docker run must use host-visible paths.
MOUNT_PROJECT_DIR="${HOST_PROJECT_DIR:-${PROJECT_DIR}}"
echo "--- Inner Docker mount path: ${MOUNT_PROJECT_DIR} ---"

# Only reset repo state when NOT in worktree/patch-applied mode.
# When WORKTREE_MODE=1, the ValidationToolkit has already applied patches
# to the working tree — do NOT wipe them with git checkout/clean.
if [ "${WORKTREE_MODE:-0}" != "1" ]; then
    echo "--- Checking out commit... ---"
    git checkout -f ${COMMIT_SHA}
    git clean -fd
fi

# Determine Docker command (with or without sudo)
DOCKER_CMD="docker"
if ! docker info > /dev/null 2>&1; then
    if sudo docker info > /dev/null 2>&1; then
        echo "Docker requires sudo. Using 'sudo docker'."
        DOCKER_CMD="sudo docker"
    else
        echo "Warning: Docker command failed. Continuing with 'docker' but expect errors."
    fi
fi

# Create persistent Maven cache volume
${DOCKER_CMD} volume create maven-cache-crate 2>/dev/null || true

echo "--- Building Docker image... ---"
# Use the helper directory as the build context (contains only the Dockerfile), not PROJECT_DIR
HELPER_DIR="${TOOLKIT_DIR:-$(dirname "$0")}"
${DOCKER_CMD} build -t ${IMAGE_TAG} "${HELPER_DIR}"

echo "--- Setting cache permissions... ---"
${DOCKER_CMD} run --rm -u root \
    -v "maven-cache-crate:/root/.m2" \
    -v "${BUILD_DIR}/build:/repo/build_outputs/build" \
    ${IMAGE_TAG} \
    chown -R root:root /root/.m2

echo "--- Building with Maven... ---"
# Build and install to local repo, skip tests
if ${DOCKER_CMD} run --rm \
    --dns=8.8.8.8 \
    -v "maven-cache-crate:/root/.m2" \
    -v "${MOUNT_PROJECT_DIR}:/repo" \
    -w /repo \
    ${IMAGE_TAG} \
    bash -c "git config --global --add safe.directory /repo && \
    export MAVEN_OPTS=\"\${MAVEN_OPTS:-} -XX:ActiveProcessorCount=${ACTIVE_CPU}\" && \
    mkdir -p /root/.m2 && \
    echo '<toolchains><toolchain><type>jdk</type><provides><version>24.0.2</version><vendor>temurin</vendor></provides><configuration><jdkHome>/opt/java/openjdk</jdkHome></configuration></toolchain></toolchains>' > /root/.m2/toolchains.xml && \
    mvn -e clean install -DskipTests -DskipITs -Dmaven.javadoc.skip=true -Dcheckstyle.skip=true -Dpmd.skip=true -Dforbiddenapis.skip=true -Denforcer.skip=true -T ${MAVEN_THREADS} --global-toolchains /root/.m2/toolchains.xml"; then
    echo "✅ Build Succeeded"
    exit 0
else
    BUILD_RC=$?
    echo "❌ Build Failed"
    echo "Inner docker build command exit code: ${BUILD_RC}"
    exit 1
fi

echo "--- Build complete for ${COMMIT_SHA:0:7} ---"
