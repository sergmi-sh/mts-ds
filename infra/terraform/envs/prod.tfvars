environment = "prod"
size = {
  zones           = 3
  control_type    = "m6i.8xlarge"
  nodes_per_zone  = 27
  worker_type     = "c6i.32xlarge"
  worker_disk_gib = 512
  pools_per_zone  = 8
  workers_min     = 512
  workers_peak    = 2119
  db_class        = "db.r6i.4xlarge"
  db_gib          = 512
  backup_days     = 30
}
