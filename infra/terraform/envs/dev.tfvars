environment = "dev"
size = {
  zones           = 1
  control_type    = "c6i.xlarge"
  nodes_per_zone  = 1
  worker_type     = "c6i.xlarge"
  worker_disk_gib = 64
  pools_per_zone  = 1
  workers_min     = 1
  workers_peak    = 1
  db_class        = "db.t4g.micro"
  db_gib          = 20
  backup_days     = 1
}
