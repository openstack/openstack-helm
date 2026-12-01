..
 This work is licensed under a Creative Commons Attribution 3.0 Unported
 License.

 http://creativecommons.org/licenses/by/3.0/legalcode

..

=====================================================
Restarting Workloads When Their Credentials Change
=====================================================

Problem Description
===================

A ``Connection`` custom resource makes its controller write the database
connection of a service into a secret that its workloads project as a
configuration snippet, for example the ``oslo.config`` snippet
``keystone-db-conn`` or the Django settings snippet of Horizon. The charts
declare it either for the db controller of the mariadb chart or for the
upstream mariadb-operator. An OpenStack service reads its configuration only
when it starts. When a ``helm upgrade`` rotates a password, the controller
alters the account and rewrites the snippet, the kubelet eventually refreshes
the projected file, but the running service keeps the old password and is
denied as soon as it reconnects. Nothing restarts it, and the upgrade fails
on its own hooks, which call the service.

Restarting the workloads is not enough by itself. A pod that the upgrade
creates starts before the controller rewrites the snippet, so it mounts the
old content. The kubelet refreshes a projected secret only when it syncs the
pod: a container that waits for the new content sees it a minute or more
later, and a check against the API alone lets the service start on the stale
file.

A first fix for keystone (https://review.opendev.org/c/openstack/openstack-helm/+/1012861)
writes the Helm release revision into the ``Connection`` and the API's pod
template, and adds an init container that waits until the projected file
carries that revision. It works, but every chart would need its own init
container, and the API restarts on every upgrade whether or not the
credentials changed.

Use cases
---------

1. An operator rotates a database password with ``helm upgrade``,
   and the upgrade succeeds with every service running on the new password.
2. An upgrade that does not change the credentials restarts nothing.
3. A service never starts on a stale credentials snippet.

Rotating a password outside Helm is not a use case: the charts render the
password secrets, and a password changes only through an upgrade.

Messaging and identity credentials do not have this problem. The RabbitMQ
topology controller and the Keystone identity controller read the passwords
the charts render, but write no secret that a service reads. The services
read those passwords from the configuration the chart renders, whose hash
is in the pod template, so a rotation already restarts them, and a new pod
mounts the new password at once.

Proposed Change
===============

Have the chart mark the credentials it expects as a comment line in the
format of the ``Connection``, so that the controller writes the mark into the
snippet together with the connection, and have ``kubernetes-entrypoint``
wait until the snippet mounted in the pod carries that mark. No new
controller, no new custom resource and no change to the controllers.

Credentials marker
------------------

The chart already knows everything the snippet is rendered from: the user,
the password, the host, the port, the database and the format. It derives a
marker from them with the ``derivePassword`` function that Helm templates
have, which runs scrypt, and keeps the SHA-256 of the result as hexadecimal
digits, and renders it twice:

* as a comment line at the top of the format of the ``Connection``, for
  example ``# credentials-marker: 3f9a0c...``;
* in the pod template, as the line the entrypoint init container waits for.

The upstream mariadb-operator renders the format as a Go template, and the db
controller of the mariadb chart renders the subset of it that the charts use.
A line without template actions comes out of both as it is, so the line
reaches the snippet with either controller.

The pod template changes only when the marker changes, so the workload rolls
only when its credentials change (use case 2).

The marker is not keyed. Whoever can read the pod template can test password
guesses against it, so a weak password, such as the defaults in the values,
could be recovered from it. A keyed marker would need a secret key in every
chart. scrypt makes each guess cost about 0.4 seconds and 35 MB instead of
the microseconds of a plain SHA-256, which puts passwords of medium strength
out of reach, but not the weak ones. The chart derives the marker once per
render, and every template that needs it reuses it.

When the password secret is not rendered by the chart, the chart does not
know the password and leaves it out of the marker, so rotating that secret
does not roll the workload. Such a rotation is outside Helm, see the use
cases.

The snippet format must have comments that start with ``#``.
``oslo.config`` files and Horizon's Python settings have them. A JSON snippet
has no comments, so it cannot be marked this way; none of the charts uses one.

Waiting for the snippet
-----------------------

A new ``kubernetes-entrypoint`` dependency, ``DEPENDENCY_FILE``, waits until
a file contains a line:

.. code-block:: json

  [{"path": "/etc/keystone/keystone.conf.d/database.conf",
    "line": "# credentials-marker: 3f9a0c..."}]

It is resolved when one of the lines of the file equals ``line``. The kubelet
replaces the files of a projected volume at once, by switching a symbolic
link to a directory with the new content, so a file with the new line is the
whole new snippet. A refreshed file does not go back, so the service opens
the new snippet (use case 3).

Like every other dependency, it is checked every two seconds until it is
resolved, without a timeout. While the init container runs, the kubelet
refreshes the mounted secret on its periodic sync of the pod, so a new pod
of a rotation waits about a minute and a half for the new snippet. That
delays the rollout, but never lets the service start on a stale snippet.

The entrypoint never logs the content of the file, also not on a mismatch:
the snippet holds the password.

Measured on Kubernetes 1.34 with a pod whose secret changes while its init
container runs:

* the file seen by a running init container is not refreshed until the next
  periodic sync, 81 to 85 seconds after the secret changed;
* after the init container exits, the kubelet refreshes the file
  asynchronously, and in 5 of 16 runs the main container started on the old
  content, so the check has to be made by the init container itself.

The dependency reads a local file, like the existing ``socket`` dependency,
so it needs no access to the API and nothing about MariaDB.

Ordering of a rotation
----------------------

#. Helm applies the new password secret, the ``Connection`` with the new
   marker and the workload with the new pod template; the rollout starts.
#. The new pod mounts the old snippet, and its init container waits.
#. The controller alters the account and rewrites the snippet with the new
   marker line.
#. The kubelet refreshes the secret on its next sync of the pod, the init
   container finds the line, and the service starts.
#. The post-upgrade hooks reach the restarted service. The bootstrap jobs
   already retry (``backoffLimit`` 1000) while the old pods are denied.

The db controller of the mariadb chart alters the account before it writes
the snippet. The upstream mariadb-operator does both in separate
reconciliations: the ``Connection`` rewrites the snippet as soon as its
format changes, and the ``User`` alters the account when it learns that the
password secret changed. It watches only secrets that have the label
``k8s.mariadb.com/watch``; for any other secret it alters the account on its
next periodic reconciliation, about 30 seconds later. Measured with
mariadb-operator 0.31.0, the snippet was rewritten 15 to 26 seconds before the
account without the label, and 10 to 85 milliseconds before it with the
label. So with the upstream API group the chart labels the password secret
it renders. The rest of the window is shorter than a refresh of the
projected secret; ``oslo.db`` also retries its first connection.

Between steps 3 and 4 the old pods are denied new database connections. With
one replica the service is down while the new pod waits, as with any
restart.

Scope
-----

* ``kubernetes-entrypoint``: the ``DEPENDENCY_FILE`` dependency.
* ``helm-toolkit``: render ``DEPENDENCY_FILE`` from a ``files`` list in the
  dependencies, as it renders ``custom_resources`` today. The chart passes the
  snippet volume in the mounts of the init container.
* keystone first, replacing the init container proposed in the change above,
  then the other charts that project a ``Connection``. Each renders the marker
  line, the file dependency and, with the upstream API group, the
  ``k8s.mariadb.com/watch`` label of its password secret, all three only
  while its value ``mariadb_db.credentials_marker`` is true, which is the
  default. Every chart uses that name for the value.

Backward compatibility
----------------------

A chart renders the marker and the file dependency only when its database
connection comes from a ``Connection`` and ``mariadb_db.credentials_marker``
is true, the default. The first upgrade to such a chart rolls the workload
once, as its pod template gains the marker. An entrypoint image without the new
dependency ignores ``DEPENDENCY_FILE``, so a chart that sets it keeps working
as today, without the wait. The controllers need no new version: they render
the line like the rest of the format.

The snippet gains the comment line, which the services ignore.

Setting ``mariadb_db.credentials_marker`` to false renders the chart as
before: no marker line, no file dependency and no watch label, so a rotation
does not restart the workload either. It is meant for a deployment that
changes the rendered ``Connection`` on its way to the cluster, for example
with a post-renderer, and drops the marker line, which would otherwise leave
the init container waiting for it. Changing the value rolls the workload once.

Security Impact
---------------

The pod template and the snippet carry an unkeyed marker derived from the
credentials with scrypt, see above: it slows down guessing the password from
the pod template but does not hide a weak one. The snippet holds the
password itself anyway. The entrypoint reads a file the pod already mounts
and needs no new RBAC.

Performance Impact
------------------

Workloads restart only when their credentials change, instead of on every
upgrade as in the keystone-only fix. A rotation delays the start of each new
pod until the kubelet's next sync of it, about a minute and a half.

Deriving the marker adds about 0.4 seconds and 35 MB to each render of a
chart that has one, measured with Helm 4.2, also for a GitOps tool that
renders the chart on every refresh.

Alternatives
------------

**Init container per chart waiting on the Helm release revision.** The
keystone-only fix above. Duplicated per chart, and restarts on every
upgrade.

**Release revision as the marker, or as the salt of the hash.** Simpler, but
the pod template changes on every upgrade, so every upgrade restarts the
service.

**Marker key in the snippet secret.** The controller would copy a marker
annotation of the ``Connection`` and the SHA-256 of the snippet into a second
key of the snippet secret, and the entrypoint would compare both with the
mounted files. It works for formats without comments, but every controller
has to write the key, and the upstream mariadb-operator does not.

**Marker as an annotation of the snippet secret, verified through the API.**
The controller copies the annotation onto the secret in the same write as the
new data, and the entrypoint reads the secret through the API, checks the
annotation, then compares the mounted file with the secret's data. It needs
a change in every controller, API access and ``get`` on secrets, which
``helm-toolkit`` would have to grant per workload with ``resourceNames``.

**Plain SHA-256 marker.** An earlier patch set of this spec. Cheap to render,
but a guess costs microseconds, so a password of medium strength could be
recovered from the pod template.

**Marker keyed with the database admin password.** Hides the password from
whoever reads the pod template, but needs the admin password in every chart,
and Helm templates have no HMAC function.

**Exit on a timeout.** When the dependency is not resolved within a timeout,
the entrypoint would exit with an error, so that the kubelet syncs the pod at
once, refreshes the secret and restarts the init container. On the same
cluster the main container then started about 8 seconds after the secret
changed instead of 85. It was not chosen because every other dependency of
the entrypoint waits without a timeout, and an init container that exits
while it still waits for a job or a service goes into a crash loop.

**Waiting on the** ``Connection`` **in kubernetes-entrypoint.** Ready, a
revision and ``observedGeneration`` tell that the controller wrote the new
snippet, but not that the pod sees it: the main container starts on the stale
file in about a third of the runs above.

**Stakater Reloader.** Restarts a workload when an annotated secret changes.
It patches objects that Helm rendered, so the next upgrade merges against
fields Helm does not own, it is one more controller to deploy, and it does
not keep a pod from starting on a stale file.

**A Dependency custom resource and a restart controller.** A new controller
only for restarts, and custom resources are applied after everything else in
a release, so they cannot gate the workloads of the same upgrade.

Implementation
==============

Assignee(s)
-----------

Primary assignee:
  smarkin (Sergiy Markin <smarkin@mirantis.com>)

Work Items
----------

* ``DEPENDENCY_FILE`` in ``kubernetes-entrypoint``, with unit tests.
* ``files`` dependencies in the ``helm-toolkit`` init container snippet.
* The marker line, the file dependency and the watch label in keystone.
* The other charts that project a ``Connection``.

Testing
=======

The CRD jobs, with the db controller of the mariadb chart and with the
upstream mariadb-operator, rotate the database password through
``helm upgrade``: the upgrade succeeds, the API deployment rolls, and keystone
issues tokens. A second upgrade with unchanged values must leave the pod
template, and so the API pods, unchanged.

Documentation Impact
====================

How a database password is rotated, in the database documentation.

References
==========

* :doc:`../2026.1/mariadb_crd`
* :doc:`../2026.1/rabbitmq_crd`
* :doc:`../2026.2/keystone_crd`
