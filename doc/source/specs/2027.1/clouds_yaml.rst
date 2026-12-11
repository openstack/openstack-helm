..
 This work is licensed under a Creative Commons Attribution 3.0 Unported
 License.

 http://creativecommons.org/licenses/by/3.0/legalcode

..

==========================================
Keystone Credentials in a clouds.yaml File
==========================================

Problem Description
===================

The charts give the Keystone credentials to their jobs and pods as
environment variables. The ``helm-toolkit.snippets.keystone_secret_openrc``
snippet renders a secret per user class, for example
``nova-keystone-admin``, with one key per variable: ``OS_AUTH_URL``,
``OS_USERNAME``, ``OS_PASSWORD`` and the others. The
``helm-toolkit.snippets.keystone_openrc_env_vars`` snippet then adds about
eleven ``env`` entries with a ``secretKeyRef`` to every container that
needs the credentials. It is called about seventy times in thirty charts.

This has three problems:

* Environment variables keep the values that the container started with. A
  long running process does not see a rotated password. The Keystone
  identity controller (see :doc:`../2026.2/keystone_crd`) is such a
  process: after ``db-sync`` resets the admin password, it keeps logging in
  with the old one. The fix that merged for it reads the secrets again
  through the Kubernetes API, from a JSON map of secret names and keys that
  the template builds out of the rendered ``env`` entries. A reviewer
  pointed out that a mounted file, read again when needed, would be much
  simpler.
* The same eleven variables are repeated in every container spec, and a
  rendered pod lists each of them. The snippet was also copied into
  containers that do not read the variables at all; those copies were
  removed in https://review.opendev.org/c/openstack/openstack-helm/+/1020288.
* The OpenStack client libraries have a standard configuration file for
  exactly this, ``clouds.yaml``. openstacksdk and the ``openstack`` command
  read it, and a deployer who knows the OpenStack tools knows the format.
  The prometheus-openstack-exporter chart already builds one in an init
  container, from the same variables.

Use cases
---------

1. A job or pod that runs the ``openstack`` command gets its credentials
   from one mounted ``clouds.yaml`` file instead of a list of variables.
2. The identity controller sees a rotated admin password without a restart
   and without reading secrets through the API.
3. A deployment that uses another Keystone authentication plugin, for
   example OIDC or application credentials, gives the charts its own
   ``clouds.yaml``.
4. An existing deployment upgrades with the same values and keeps working,
   also when it sets ``identity.openrc`` or has its own scripts in the
   values. It moves to the file when it is ready.

Proposed Change
===============

The mode
--------

Every chart in the scope gets a new value:

.. code-block:: yaml

  identity:
    mode: openrc

The value is either ``openrc`` or ``clouds``; any other value fails the
render. A container that needs the Keystone credentials gets either the
variables or the file, never both:

* ``openrc``: the container gets the ``OS_*`` variables from
  ``keystone_openrc_env_vars``, with ``identity.openrc.exclude_vars`` and
  ``identity.openrc.extra_vars`` applied, as today. It gets no file and no
  ``OS_CLOUD``.
* ``clouds``: the container gets the file and the two variables
  ``OS_CLOUD`` and ``OS_CLIENT_CONFIG_FILE``, and no other ``OS_*``
  variable. ``identity.openrc`` is not read.

The default in 2027.1 is ``openrc``, so a deployment that does not set the
value works as today. How the default moves to ``clouds`` is described in
`Moving the default to clouds`_.

The two are never mixed because the client would mix them. With
python-openstackclient 10.7.0 and openstacksdk 4.26.0, when a cloud is
named, each ``OS_*`` variable that is set overrides the same value in the
file: ``OS_AUTH_URL``, ``OS_USERNAME``, ``OS_PASSWORD``, the project and
domain names, ``OS_AUTH_TYPE``, ``OS_REGION_NAME``, ``OS_INTERFACE`` and
``OS_CACERT``. An ``OS_REGION_NAME`` that the file does not list is an
error. ``openstack configuration show -c auth.username`` still prints the
value from the file, while the login uses the variable. A container with
both would log in with a mix of the two sources, and nothing would show
it.

The mode is a value of each chart, since each chart is a separate release.
A deployment can move its charts to ``clouds`` one at a time.

The clouds.yaml secret
----------------------

A new snippet, ``helm-toolkit.snippets.keystone_secret_clouds_yaml``, takes
the same arguments as ``keystone_secret_openrc``: the user class, the
identity endpoint and the context. It renders one secret data key,
``clouds-<user class>.yaml``. The value is a complete ``clouds.yaml`` with
one cloud, named after the user class:

.. code-block:: yaml

  clouds:
    admin:
      auth:
        auth_url: http://keystone-api.openstack.svc.cluster.local:5000/v3
        username: admin
        password: password
        project_name: admin
        project_domain_name: default
        user_domain_name: default
        default_domain_id: default
      region_name: RegionOne
      interface: internal
      identity_api_version: 3
      cacert: /etc/ssl/certs/openstack-helm.crt

The values come from ``endpoints.identity.auth.<user class>``, the same
values that ``keystone_secret_openrc`` reads. ``cacert`` is rendered when
the user class has ``cacert`` set, as ``OS_CACERT`` is today.
``auth.default_domain_id`` comes from the value that ``OS_DEFAULT_DOMAIN``
comes from today; a top level ``default_domain`` in the file is not read
by the client.

Every chart in the scope gets a new template,
``templates/secret-clouds.yaml``. It renders one secret, named by the new
value ``secrets.identity.clouds`` (default ``<chart>-keystone-clouds``),
with one key for each user class that the chart's containers use. It is
rendered when ``identity.mode`` is ``clouds`` and the new value
``manifests.secret_clouds`` is ``true``, its default.

The secret has one key per user class, and not one ``clouds.yaml`` with
every cloud, so that a pod gets the credentials it gets today and no more.
A test pod that runs as the ``test`` user must not receive the admin
password.

The openrc secrets, ``<chart>-keystone-<user class>``, are rendered in both
modes. The ``ks-user`` jobs read the password of the user they create from
them, and tools outside the charts may read them. The same holds for the
backup's openrc secret in the mariadb and postgresql charts,
``secrets.identity.<primary_user_class>``, for example
``mariadb-backup-user``, which holds the primary and the failover
credentials. It is not removed together with the ``openrc`` mode, but
deprecated first (see `Moving the default to clouds`_).

Using the file
--------------

In the ``clouds`` mode a container mounts the key of its user class from
the secret as ``/etc/openstack/clouds.yaml``. The mount is a volume with
``items``, not a ``subPath`` mount, so that the kubelet refreshes the file
when the secret changes. The volume hides anything that the image has in
``/etc/openstack``. The container gets two plain variables:

* ``OS_CLOUD``, the user class, which selects the cloud;
* ``OS_CLIENT_CONFIG_FILE``, the path of the file. openstacksdk also
  searches ``/etc/openstack`` by default, but it searches the current
  directory first, so the path is set explicitly.

New helm-toolkit snippets render the variables, the volume and the mount,
in the way ``tls_volume`` and ``tls_volume_mount`` do for the CA. They read
``identity.mode`` themselves: in the ``openrc`` mode the variables snippet
renders the ``OS_*`` variables and the volume and mount snippets render
nothing. A chart template calls the same snippets in both modes.

Programs configured with oslo.config
------------------------------------

The OpenStack services, for example ``nova-api`` or ``neutron-server``,
do not read the ``OS_*`` variables or ``clouds.yaml``. They get their
Keystone credentials from their own configuration file, in sections such as
``[keystone_authtoken]``, ``[service_user]`` or ``[placement]``, which the
chart renders into the service's configuration secret. ``identity.mode``
does not change them, in either mode. A rotated password reaches them
through that secret, whose hash restarts them (see
:doc:`credentials_rotation`). A deployment that wants another
authentication plugin for a service sets it in the service's
configuration, as today.

Scripts
-------

A script that only runs ``openstack`` commands works in both modes without
a change: the client reads ``OS_CLOUD`` and the file in the ``clouds``
mode, and the variables in the ``openrc`` mode. The scripts do not set any
``OS_*`` variable of their own and do not pass ``--os-cloud``.

Some scripts need a value in the shell, for example ``${OS_REGION_NAME}``
in the ``ks-service`` and ``ks-endpoints`` scripts. In the ``openrc`` mode
the value is in the variable, as today. In the ``clouds`` mode the script
reads it from the file:

.. code-block:: shell

  openstack configuration show -f value -c region_name
  openstack configuration show -f value -c auth.username

The command only reads the configuration and does not call Keystone. It
prints ``<redacted>`` for the password unless ``--unmask`` is given.

A script that runs in both modes uses the variable when it is set and the
file otherwise:

.. code-block:: shell

  region=${OS_REGION_NAME:-$(openstack configuration show -f value \
                               -c region_name)}

The chart's own scripts are templates and could branch on the mode at
render time, but they use this form too, so that one rule covers every
script. This was tested with python-openstackclient 10.7.0 in both modes.

A Python program reads ``os.environ`` in the ``openrc`` mode and the file
in the ``clouds`` mode. ``openstack.connect()`` reads either, so a program
that only uses openstacksdk works in both modes without a change.

Scripts from the values
-----------------------

Some jobs run a script that the deployment gives in the values:
``bootstrap.script`` of the helm-toolkit ``bootstrap`` job and of the nova
and swift bootstrap jobs, and nova's ``wait_for_computes`` script. The
charts insert these scripts as they are, so they cannot branch on the mode
at render time.

Of the default scripts in the values, only keystone's ``bootstrap.script``
reads ``OS_*`` variables today. It changes to the form that works in both
modes:

.. code-block:: shell

  user=${OS_USERNAME:-$(openstack configuration show -f value \
                          -c auth.username)}
  domain=${OS_DEFAULT_DOMAIN:-$(openstack configuration show -f value \
                                  -c auth.default_domain_id)}
  openstack role add --user="${user}" --domain="${domain}" admin

A deployment's own script works in the ``openrc`` mode without a change.
Before the deployment sets ``identity.mode: clouds`` for a chart, it
changes the scripts of that chart that read ``OS_*`` variables in the same
way. A script that only runs ``openstack`` commands needs no change.

Moving the default to clouds
----------------------------

The ``clouds`` mode becomes the default in three steps:

#. In 2027.1, ``identity.mode`` is added with the default ``openrc``. The
   charts' scripts and the default scripts in the values use the form that
   works in both modes. The CI jobs listed under `Testing`_ run the
   ``clouds`` mode. A deployment moves when it is ready.
#. In a later series, the default changes to ``clouds``, and the
   ``openrc`` mode, ``identity.openrc`` and the backup's openrc secret are
   deprecated. A deployment that upgrades with the same values moves to
   the file. The default scripts in the values already work in this mode.
   The release note of that series tells deployments that their own
   scripts in the values must read the values as the default scripts do,
   or that they set ``identity.mode: openrc`` until they have changed
   them.
#. At least one series after that, the ``openrc`` mode,
   ``identity.openrc`` and the ``keystone_openrc_env_vars`` snippet are
   removed. The charts' scripts and the default scripts in the values drop
   the variable part of the form and read the file only, for example:

   .. code-block:: shell

     user=$(openstack configuration show -f value -c auth.username)

   The backup's openrc secret is not removed in this series. No container
   of the charts reads it any more, but tools outside the charts may run
   the backup and restore scripts with its variables, which the run-time
   choice still supports. It stays deprecated and is removed at least one
   series later, with a release note.

Other tools
-----------

Some consumers of the credentials are not plain ``openstack`` commands. A
tool that the ``openstack`` command or openstacksdk can replace uses one
code path for both modes. A tool that reads the values itself branches on
``identity.mode`` at render time. The backup and restore scripts are the
exception: they choose at run time, as described below.

* The mariadb and postgresql backups replace the ``swift`` command with
  ``openstack container`` and ``openstack object`` commands in both modes;
  ``swift stat`` becomes ``openstack container show``. The backup already
  uses ``openstack`` for everything else. The throttle lock gets its
  ``X-Delete-After`` header, which makes a lock left by a crashed backup
  expire, from a short openstacksdk call,
  ``openstack.connect().object_store.set_object_metadata(lock, container,
  delete_after=...)``, because ``openstack object set`` only sets
  ``X-Object-Meta-*`` headers. ``openstack.connect()`` reads either mode.
* The helm-toolkit backup and restore scripts, ``_backup_main.sh.tpl`` and
  ``_restore_main.sh.tpl``, use failover credentials, the user class
  ``failover_user_class``. The backup sends an archive to the failover
  RGW when the primary one fails, and the restore lists, gets and deletes
  the archives of both. These scripts choose the mode at run time, not
  from ``identity.mode`` at render time: when ``OS_CLOUD`` is set they use
  the file, otherwise the variables. The chart renders the scripts into
  its bin configmap, and a container that gets the variables of the
  backup's openrc secret can run them whatever ``identity.mode`` the
  chart has.

  With the variables, failover is configured when the ``OS_*_FAILOVER``
  variables are set, and the scripts use them in place of the ``OS_*``
  variables, as today.

  With the file, the clouds secret has a key for the primary and for the
  failover user class, as the backup's openrc secret has today. The volume
  mounts them as two files, ``clouds.yaml`` and ``clouds-failover.yaml``.
  The container gets two more plain variables, ``RGW_FAILOVER_CLOUD``, the
  failover user class, and ``RGW_FAILOVER_CLIENT_CONFIG_FILE``, the path
  of the second file. Failover is configured when both are set, and the
  scripts then set ``OS_CLOUD`` and ``OS_CLIENT_CONFIG_FILE`` to them.
  openstacksdk loads only the first ``clouds.yaml`` it finds, so
  ``OS_CLOUD`` alone cannot select a cloud from the second file. The two
  variables have no ``OS_`` prefix, so the container still has no
  ``OS_*`` variable other than ``OS_CLOUD`` and ``OS_CLIENT_CONFIG_FILE``.

  In both cases the scripts switch to the failover credentials in a
  subshell, so the primary credentials are back when the subshell ends
  and nothing has to be saved and restored by hand. Today the restore
  script tests the ``OS_*_FAILOVER`` variables only before it lists the
  archives; with the file and no such variables it would list only the
  primary archives and get or delete a failover archive from the primary
  RGW. The run-time choice covers every failover step.
* The ``gnocchi`` and ``aodh`` commands are replaced by the
  ``openstack metric`` and ``openstack alarm`` commands of the same client
  libraries, in both modes. The gnocchi resources cleaner, the gnocchi
  test and the aodh test run on the openstack-client image, which gets
  ``gnocchiclient`` and ``aodhclient``. The standalone commands do not read
  ``clouds.yaml``.
* rally reads only the ``OS_*`` variables (``--fromenv``) or a spec file.
  In the ``openrc`` mode the rally scripts use the variables, as today. In
  the ``clouds`` mode they build the spec file from ``clouds.yaml`` with
  PyYAML, which rally depends on, as the rally test script builds it from
  the variables today.
* The ceph-rgw init container writes the credentials into ``ceph.conf``.
  In the ``openrc`` mode it reads the variables, as today. In the
  ``clouds`` mode it reads the values with
  ``openstack configuration show --unmask``; the ceph-daemon image has
  ``python3-openstackclient``.
* The horizon selenium test reads the user name and password from the
  variables in the ``openrc`` mode, as today, and from the file with
  PyYAML in the ``clouds`` mode. The osh-selenium image gets PyYAML in its
  virtual environment.
* The prometheus-openstack-exporter builds ``clouds.yaml`` from the
  variables in an init container in the ``openrc`` mode, as today. In the
  ``clouds`` mode it mounts the new secret and has no init container.

A deployment's own clouds.yaml
------------------------------

A deployment that uses another authentication plugin sets
``identity.mode: clouds`` and ``manifests.secret_clouds: false``, and
points ``secrets.identity.clouds`` at its own secret. That secret has the
same keys, ``clouds-<user class>.yaml``, and each holds a cloud named after
the user class. Any option that openstacksdk accepts in ``clouds.yaml`` can
be used, for example ``auth_type: v3oidcaccesstoken``. The charts do not
look inside the file, and in the ``clouds`` mode no ``OS_*`` variable
overrides it. A script that reads a value such as ``auth.username`` needs
that value in the file; a plugin without a user name has none.

``identity.openrc``
-------------------

``identity.openrc.exclude_vars`` and ``identity.openrc.extra_vars`` are the
current way to use another authentication plugin. They apply only in the
``openrc`` mode. In the ``clouds`` mode another plugin is configured
through the deployment's own ``clouds.yaml``.

An ``extra_vars`` entry can take its value from any secret or configmap,
and a chart cannot copy such a value into a file it renders. So these
values are not translated into the rendered ``clouds.yaml``. A deployment
that uses them moves to its own ``clouds.yaml`` secret before it sets the
``clouds`` mode. ``identity.openrc`` is deprecated and removed with the
``openrc`` mode.

The identity controller
-----------------------

In the ``openrc`` mode the controller works as today: it loads its
authentication plugin from the environment, so that ``identity.openrc``
works, and sees a rotated admin password by reading the secrets through
the Kubernetes API, from ``IDENTITY_CONTROLLER_CREDENTIAL_REFS``.

In the ``clouds`` mode the controller mounts the ``admin`` key of the
Keystone chart's clouds secret as ``/etc/openstack/clouds.yaml``, through a
volume without ``subPath``, and connects with
``openstack.connect(cloud="admin")``. It does not get
``IDENTITY_CONTROLLER_CREDENTIAL_REFS``.

When Keystone refuses its login, the controller reads the file again. If
the content differs from the content its connection was built from, it
builds a new connection and logs in at once; otherwise it waits with the
growing delay it uses today. The kubelet refreshes the file up to about a
minute and a half after the secret changes (see
:doc:`credentials_rotation`). The secret changes before ``db-sync`` sets the
new password in Keystone, so most of that delay has usually passed when
Keystone refuses the old password.

For the ``clouds`` mode, this replaces the statement in
:doc:`../2026.2/keystone_crd` that the controller loads its authentication
plugin from the environment. The API read and
``IDENTITY_CONTROLLER_CREDENTIAL_REFS`` are removed with the ``openrc``
mode. The controller's RBAC role does not change: it still reads the
password secrets of the ``User`` resources.

Scope
-----

Every container that gets the variables from ``keystone_openrc_env_vars``
today changes to the new snippets, which follow ``identity.mode``: the
``ks-user``, ``ks-service``, ``ks-endpoints`` and ``bootstrap`` jobs of
helm-toolkit, the chart jobs, cron jobs and init containers, the helm test
pods, the identity controller, and the consumers listed under
`Other tools`_.

Backward compatibility
----------------------

With the same values, a chart stays in the ``openrc`` mode and does not
render the clouds secret. The containers get the same variables as today.
The rendered scripts change where this spec changes them: the form that
works in both modes, ``openstack`` instead of ``swift`` in the backups and
``openstack metric`` and ``openstack alarm`` instead of ``gnocchi`` and
``aodh``. The pods and jobs that use these scripts restart once.

When a deployment sets ``identity.mode: clouds`` for a chart, the chart's
pods and jobs restart once with the file instead of the variables. Anyone
who runs ``openstack`` with ``kubectl exec`` in such a container finds
``OS_CLOUD`` instead of the ``OS_*`` variables. The command works the same
way.

Security Impact
---------------

In the ``openrc`` mode nothing changes. In the ``clouds`` mode the new
secret holds the same credentials as the openrc secrets of the same chart,
so there is one more copy of each password in the namespace. A pod mounts
one user class, as today. The password moves from the environment of the
container's processes, which every child process inherits, to a file in
the container. Any process of the container can still read the file, as it
could read the environment.

Performance Impact
------------------

Small. A script that reads a value in the ``clouds`` mode runs
``openstack configuration show``, which starts a Python process, about half
a second per value on a laptop. The jobs that do this run once per
deployment or upgrade.

Alternatives
------------

**Give the containers both the file and the variables, with no mode.** A
deployment's script that reads ``${OS_USERNAME}`` keeps working. But the
variables override the file in the login, as described in `The mode`_, so
the file would not be the source of the credentials, and a rotated
password in the file would not be used while the variable holds the old
one. With a deployment's own ``clouds.yaml`` the chart's variables would
silently replace its values.

**The clouds mode as the default in 2027.1.** The file is used at once. But
a deployment whose script in the values reads ``${OS_USERNAME}`` fails on
an upgrade with the same values, and the chart cannot see what such a
script reads.

**Keep the variables.** The identity controller then needs its own way to
see a rotation: the merged API read, or files per variable.

**One file per variable.** The variables that come from a secret are
projected as files, one per variable, and the controller loads them into
its environment. It was written for the controller and keeps
``identity.openrc`` working, but it is not a format any tool reads, and
each program has to load the files itself.

**One clouds.yaml with every user class.** Simpler to mount, but every pod
would receive every password of its chart, also the test pods.

**Translate identity.openrc into the rendered clouds.yaml.** A plain value
can be translated, but a value from another secret cannot, and that is the
point of ``extra_vars``.

**Keep the variables for the tools that do not read clouds.yaml.** Less
work, but those containers would not see a rotation, and the ``clouds``
mode would not be free of the variables.

**Build clouds.yaml in an init container from the variables.** What the
exporter does today. The file is not refreshed after a rotation, and the
variables are still in the pod spec.

Implementation
==============

Assignee(s)
-----------

Primary assignee:
  kozhukalov (Vladimir Kozhukalov <kozhukalov@gmail.com>)

Work Items
----------

#. Images: ``gnocchiclient`` and ``aodhclient`` in the openstack-client
   image, PyYAML in the osh-selenium image.
#. ``helm-toolkit``: the ``keystone_secret_clouds_yaml`` snippet, and the
   snippets for the variables, the volume and the mount, which follow
   ``identity.mode``.
#. The charts in the scope: ``identity.mode``,
   ``templates/secret-clouds.yaml`` and its values, the scripts and the
   default scripts in the values in the form that works in both modes, the
   consumers under `Other tools`_, and a
   ``values_overrides/<chart>/identity-clouds.yaml`` file that sets the
   ``clouds`` mode.
#. The identity controller: the ``clouds`` mode, and reading the file again
   after a refused login.

Testing
=======

The compute-kit, TLS and CRD jobs deploy their charts with
``identity-clouds.yaml``, and the other jobs keep the default, so both
modes are deployed. The compute-kit jobs run the ``ks-user``,
``ks-service`` and ``ks-endpoints`` jobs of several charts and the cinder,
glance and nova jobs in the scope. The TLS job checks ``cacert``. The CRD
job runs the identity controller. A rotation test changes the admin
password with ``helm upgrade`` in the CRD job and checks that the
controller's resources become Ready again without a restart of the
controller. The helm tests cover the test pods. The consumers under
`Other tools`_ are tested by running them in the ``clouds`` mode: a rally
task, a backup with ``remote_backup`` enabled and failover credentials,
and ceph-rgw with Keystone authentication. Every changed chart is rendered
in both modes, and in the ``openrc`` mode also with ``identity.openrc``
set.

Documentation Impact
====================

The chart documentation describes ``identity.mode``,
``secrets.identity.clouds``, ``manifests.secret_clouds``, the format of a
deployment's own secret, and how a script reads a value in both modes. The
2027.1 release note announces the ``clouds`` mode and tells deployments
with their own scripts in the values to change them before they set it.
The release notes of the later steps are described in
`Moving the default to clouds`_.

References
==========

* :doc:`../2026.2/keystone_crd`
* :doc:`credentials_rotation`
* https://review.opendev.org/c/openstack/openstack-helm/+/1019594, the fix
  that reads the secrets through the API, and its review comment
* https://docs.openstack.org/openstacksdk/latest/user/config/configuration.html
