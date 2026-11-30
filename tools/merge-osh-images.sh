#!/bin/bash
#
# Merge openstack/openstack-helm-images into openstack/openstack-helm.
#
# The two repositories have many directories with the same name (nova/
# is a chart here and an image there, and so are cinder, glance,
# keystone, mariadb and ~30 more). So the image files are first moved
# under images/ with git filter-repo, which rewrites the whole history.
# Then the merge has no conflicts.
#
# Zuul reads only zuul.d/ in the repository root, so nothing under
# images/zuul.d/ is loaded. No image job is defined and no image job
# runs until a follow-up Gerrit change moves the job definitions out of
# images/ and adds them to the pipelines.
#
# The script writes only to the current directory and pushes nothing.

# git filter-repo is a separate tool, not part of git. Check for it
# before cloning anything, so that the script fails straight away rather
# than half way through.
if ! git filter-repo --version >/dev/null 2>&1; then
    cat >&2 <<'EOF'
error: git-filter-repo is not installed

It is needed to move the image files under images/ in the whole history.
It is a single python program and not part of git. Install it with one
of:

    apt install git-filter-repo     # Debian, Ubuntu
    dnf install git-filter-repo     # Fedora, RHEL
    brew install git-filter-repo    # macOS
    pip install git-filter-repo

EOF
    exit 1
fi

set -ex

OSH=https://opendev.org/openstack/openstack-helm.git
IMAGES=https://opendev.org/openstack/openstack-helm-images.git

# Fill this in: the openstack-discuss thread that agreed the merge.
THREAD="https://lists.openstack.org/archives/list/openstack-discuss@lists.openstack.org/message/26VXLUPHY2G6LEKNVOV2MHCTR35RPVCR/"

# Move every image file under images/, keeping the full history.
# git filter-repo requires a fresh clone and removes the origin remote
# afterwards, so this clone cannot be pushed back by accident.
git clone "$IMAGES" openstack-helm-images
git -C openstack-helm-images filter-repo --to-subdirectory-filter images

# Merge the rewritten history into openstack-helm.
git clone "$OSH" openstack-helm
git -C openstack-helm remote add images ../openstack-helm-images
git -C openstack-helm fetch images master
git -C openstack-helm merge --allow-unrelated-histories --no-ff images/master \
    -m "Merge openstack-helm-images into openstack-helm

The openstack-helm and openstack-helm-images are merged into one. See
$THREAD.

Everything from openstack-helm-images is under images/, with its history
intact. Zuul reads only zuul.d/ in the repository root, so no image job
is defined yet. Moving the job definitions, the playbooks and the roles
out of images/ and adding the jobs to the pipelines is a follow-up
change."
git -C openstack-helm remote remove images

set +x

# Show what came out, so it can be checked before pushing.
echo
echo "Merged. The result is in $(pwd)/openstack-helm"
echo
echo "Image commits kept:     $(git -C openstack-helm rev-list --count HEAD -- images/)"
echo "Image files:            $(git -C openstack-helm ls-files images | wc -l)"
echo "Changed outside images: $(git -C openstack-helm diff --name-only HEAD^1 HEAD -- . ':(exclude)images' | wc -l)"
echo
echo "To push it:  git -C $(pwd)/openstack-helm push gerrit master"
