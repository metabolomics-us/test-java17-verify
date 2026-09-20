# Woodpecker CI on the cluster

Staged on beegfs because compute nodes do not see the head`s /usr/local.

  bin/     the agent binary the sbatch job runs
  images/  apptainer images, one per pipeline environment
  logs/    sbatch stdout, one file per dispatched agent

Agents here are EPHEMERAL: `--single-workflow` runs one workflow and
exits, and an empty `--agent-config` keeps them stateless so they
unregister rather than accumulating as phantoms in the server.

The dispatcher that submits them lives on the head at
/usr/local/bin/woodpecker-dispatch and runs from cron.
