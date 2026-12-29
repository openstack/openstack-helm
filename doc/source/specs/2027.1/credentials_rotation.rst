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

The first patch sets of the fix
(https://review.opendev.org/c/openstack/openstack-helm/+/1012861), which
now implements this spec, covered only keystone. They wrote the Helm
release revision into the ``Connection`` and the API's pod template, and
added an init container that waited until the projected file carried that
revision. It worked, but every chart would have needed its own init
container, and the API restarted on every upgrade whether or not the
credentials changed.

Use cases
---------

1. An operator rotates a database password with ``helm upgrade`` and raises
   the credentials revision of the chart in the same values, and the upgrade
   succeeds with every service running on the new password.
2. An upgrade that does not change the credentials restarts nothing.
3. After an upgrade that raised the revision, a service never starts on a
   stale credentials snippet.
4. Nothing in the pod template lets whoever can read it guess a password.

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
controller and no new custom resource. Of the controllers, only the db
controller of the mariadb chart changes, so that it never writes the mark
with a password that the account does not take yet.

Credentials marker
------------------

The marker is a revision of the credentials, the chart value
``mariadb_db.credentials_revision``, 0 by default. The chart renders it
twice:

* as a comment line at the top of the format of the ``Connection``, for
  example ``# credentials-marker: 3``;
* in the pod template, as the line the entrypoint init container waits for.

The upstream mariadb-operator renders the format as a Go template, and the db
controller of the mariadb chart renders the subset of it that the charts use.
A line without template actions comes out of both as it is, so the line
reaches the snippet with either controller.

The pod template changes only when the revision changes, so an upgrade that
keeps it restarts nothing (use case 2).

The marker is not derived from the credentials. Any function of the password
that the chart can compute without a secret key can be tested against
password guesses by whoever reads the pod template, and reading pods is
granted much more widely than reading secrets (use case 4). So whoever
changes the credentials of a ``Connection``, the password or anything else
the snippet is rendered from, raises ``mariadb_db.credentials_revision`` in
the same values, and the workload rolls. A change without a new revision
leaves the workload running on the old snippet, as before this change, and a
pod that starts meanwhile does not wait for the new snippet either, as the
old one carries the same line. A new revision without a change restarts the
workload once.

A password secret that the chart does not render is rotated outside Helm,
so the revision cannot come with it. The rotation takes two steps, in this
order:

#. Rotate the secret. The controller alters the account and rewrites the
   snippet with the old marker. From then on the running services are
   denied new connections.
#. Right after, upgrade the chart with a new revision. The workloads roll,
   and their new pods find the new marker next to the new password.

The other order does not work: the new revision would roll the workloads
onto the old password, and the rotation after it would rewrite the snippet
without a new marker, so nothing would restart them.

The snippet format must have comments that start with ``#``.
``oslo.config`` files and Horizon's Python settings have them. Some
``Connection`` resources render the connection as a bare URI instead, which
is read into an environment variable and cannot carry the line: those of
grafana, powerdns and skyline, and the cell0 database of nova. Of these, only
the grafana deployment reads one in a long running workload. It gets no
marker, but a liveness probe. ``ALTER USER`` does not end the sessions that
are already open, so after a rotation grafana keeps working on its open
connections, and ``/api/health``, which fails only while grafana cannot reach
its database, keeps passing. So the probe also compares ``GF_DATABASE_URL``
with the same key of the ``Connection`` secret, mounted as a volume, which
the kubelet updates when the secret changes. Once the controller writes the
new URI, the probe fails and the kubelet restarts the container. It resolves
an environment variable from a secret each time it creates the container, so
the restarted container gets the new URI. The others are read only by jobs.

Jobs and cron jobs do not wait either. Their pods do not outlive one run, a
job retries in a new pod that mounts the current snippet, and a cron job's
next run does too.

The services of powerdns and skyline keep the connection rendered from the
values into their configuration secret, and only their database jobs read the
URI of the ``Connection``. A password rotation changes that secret. Its hash is
already in the pod template of skyline, which therefore restarts without the
marker and is not changed. powerdns has only the hash of its scripts there, so
a rotation leaves its server on the old password: its deployment gains the hash
of its configuration secret, whatever ``mariadb_db.credentials_marker`` says,
as the other charts have.

A chart that projects the snippet only in some configurations makes its
workloads wait only in those: gnocchi projects its indexer snippet only when
the indexer is not PostgreSQL.

Waiting for the snippet
-----------------------

A new ``kubernetes-entrypoint`` dependency, ``DEPENDENCY_FILE``, waits until
a file contains a line:

.. code-block:: json

  [{"path": "/etc/keystone/keystone.conf.d/database.conf",
    "line": "# credentials-marker: 3"}]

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

The new marker must never reach the snippet with the old password. The
account still takes the old password until the controller alters it, so a
check of the connection would pass, the pods would find the line and start,
and once the account is altered they would be denied with nothing to restart
them, as the marker does not change again.

The db controller of the mariadb chart reconciles the ``User`` resources
before the ``Connection`` resources in each sweep, but reads each secret once
per sweep and checks a connection after it writes the snippet. When Helm
changes the password secret and the ``Connection`` while a sweep runs, the
``Connection`` comes with the new marker and the password that the ``User``
read before. So the controller reads the password of a ``Connection`` from
the API instead of the sweep's cache, and checks the connection before it
writes the snippet instead of after. Helm applies the secret before the
``Connection``, so a ``Connection`` with the new marker comes with the new
password, which the check refuses until the ``User`` has altered the
account. The snippet with the new marker is written only once the account
takes its password.

The upstream mariadb-operator does both in separate reconciliations: the
``Connection`` rewrites the snippet as soon as its format changes, and the
``User`` alters the account when it learns that the password secret changed.
It watches only secrets that have the label ``k8s.mariadb.com/watch``; for
any other secret it alters the account on its next periodic reconciliation,
about 30 seconds later. Measured with mariadb-operator 0.31.0, the snippet
was rewritten 15 to 26 seconds before the account without the label, and 10
to 85 milliseconds before it with the label. So with the upstream API group
the chart labels the password secret it renders. The rest of the window is
shorter than a refresh of the projected secret; ``oslo.db`` also retries its
first connection.

The upstream ``Connection`` reads the password from the operator's cache of
secrets, and writes the snippet before its health check. When that cache
still holds the old password as the ``Connection`` with the new marker
arrives, it writes the new marker with the old password. Helm writes the
secret first, so this window is the delay between two watch events of the
operator, usually milliseconds. It is a known limitation with the upstream
operator: a service denied after a rotation is restarted by raising the
revision once more, which rewrites the snippet with the password then in the
cache. Reading the password with the operator's API reader would close the
window; that is a change to propose upstream.

Between steps 3 and 4 the old pods are denied new database connections. With
one replica the service is down while the new pod waits, as with any
restart.

Scope
-----

* ``kubernetes-entrypoint``: the ``DEPENDENCY_FILE`` dependency.
* The db controller of the mariadb chart: read the password of a
  ``Connection`` from the API, and check the connection before writing the
  snippet.
* ``helm-toolkit``: render ``DEPENDENCY_FILE`` from a ``files`` list in the
  dependencies, as it renders ``custom_resources`` today, and helpers that
  render the marker line and add the file dependency and the snippet mount to
  the init container of a workload, so that each chart needs a line per
  ``Connection`` and per workload.
* Every chart whose long running workloads read a ``Connection`` snippet,
  except grafana, in one change, the one above. Each renders the marker line,
  the file dependency of those workloads and, with the upstream API group,
  the ``k8s.mariadb.com/watch`` label of its password secrets, all only while
  its value ``mariadb_db.credentials_marker`` is true, with
  ``mariadb_db.credentials_revision`` as the marker. The value is false by
  default, see below. Every chart uses these names for the values.
* powerdns, in the same change: the hash of its configuration secret in the
  pod template of its deployment.
* grafana, in the same change: a liveness probe on ``/api/health`` that, with
  a ``Connection``, also compares ``GF_DATABASE_URL`` with the mounted
  secret.

Backward compatibility
----------------------

A chart renders the marker and the file dependency only when its database
connection comes from a ``Connection`` and ``mariadb_db.credentials_marker`` is
true. The value is false by default, so the charts render as before: a new
value keeps the current behaviour, and turning the marker on asks the deployer
to upgrade the mariadb chart first and to rotate a password secret managed
outside the chart in the order above. Turning it on rolls the workload once, as
its pod template gains the marker. An entrypoint image without the new
dependency ignores ``DEPENDENCY_FILE``, so a chart that sets it keeps working
as today, without the wait. The controllers render the line like the rest of
the format. A db controller of the mariadb chart without the change above
renders it too, but can write the new marker with the old password. So the
mariadb chart, with its db controller, is upgraded first, before any chart that
renders the marker.

The snippet gains the comment line, which the services ignore.

The powerdns deployment gains the hash of its configuration secret, so it
rolls once on the first upgrade, whatever ``mariadb_db.credentials_marker``
says.

The grafana container gains its liveness probe and, with a ``Connection``, the
volume of its secret. The probe also restarts grafana when its database is
down for longer than the probe allows, and after any change of the secret,
also one made outside the chart.

With ``mariadb_db.credentials_marker`` false, the chart renders no marker
line, no file dependency and no watch label, so a rotation does not restart
the workload either. It stays false also for a deployment that changes the
rendered ``Connection`` on its way to the cluster, for example with a
post-renderer, and drops the marker line, which would otherwise leave the
init container waiting for it. Changing the value rolls the workload once.

Security Impact
---------------

The pod template carries the revision of the credentials, which tells
nothing about them. The entrypoint reads a file the pod already mounts
and needs no new RBAC.

Performance Impact
------------------

Workloads restart only when their credentials change, instead of on every
upgrade as in the first patch sets of the keystone fix. A rotation delays the
start of each new pod until the kubelet's next sync of it, about a minute and a
half.

Alternatives
------------

**Init container per chart waiting on the Helm release revision.** The first
patch sets of the keystone fix above. Duplicated per chart, and restarts on
every upgrade.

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

**Marker derived from the credentials.** A SHA-256, or ``derivePassword``,
which runs scrypt, of the credentials including the password. It rolls the
workload on a change of the credentials without a new revision, but whoever
can read the pod template can test password guesses against it: scrypt only
slows that down, and a weak password, such as the defaults in the values, is
found at once. Helm templates have no HMAC, and a key would have to be the
same secret value set for every chart.

**Marker kept in the cluster with** ``lookup``. The chart would compare the
rendered password with the one in the cluster and keep the previous marker
while they are equal. ``lookup`` returns nothing in ``helm template`` and in
GitOps tools that render with it, so there the marker would change on every
render.

**Marker keyed with the database admin password.** Hides the password from
whoever reads the pod template, but needs the admin password in every chart,
and Helm templates have no HMAC function.

**Password secret named after the revision.** The chart would render the
password secret under a name with the revision, so that a controller never
finds the old password under the name a new ``Connection`` refers to. It
closes the window with either controller, without changing them, but every
reference to the password secret changes its name on every rotation, and a
password secret that the chart does not render cannot be renamed.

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
* The fresh password and the check before the write in the db controller of
  the mariadb chart.
* ``files`` dependencies in the ``helm-toolkit`` init container snippet.
* The ``helm-toolkit`` helpers for the marker line and the file dependency.
* The marker line, the file dependency and the watch label in every chart
  whose long running workloads read a ``Connection`` snippet.
* The hash of the configuration secret in the powerdns deployment.
* The liveness probe of grafana.

Testing
=======

The CRD jobs, with the db controller of the mariadb chart and with the
upstream mariadb-operator, turn on ``mariadb_db.credentials_marker`` of
keystone, then rotate the database password and raise
``mariadb_db.credentials_revision`` through ``helm upgrade``: the upgrade
succeeds, the API deployment rolls, and keystone issues tokens. A second
upgrade with unchanged values must leave the pod template, and so the API
pods, unchanged.

Documentation Impact
====================

How a database password is rotated, in the database documentation. The mariadb
chart is upgraded first, then ``mariadb_db.credentials_marker`` is turned on in
the charts. A password that the chart renders is rotated with a new
``mariadb_db.credentials_revision`` in the same upgrade. A password secret
managed outside the chart is rotated first, and the chart is upgraded with a
new revision right after.

References
==========

* :doc:`../2026.1/mariadb_crd`
* :doc:`../2026.1/rabbitmq_crd`
* :doc:`../2026.2/keystone_crd`
