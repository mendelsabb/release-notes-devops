# One managed PostgreSQL per application environment. Replaces the in-cluster
# StatefulSet used on kind (DECISIONS.md: "Postgres is persistent, not HA").
# The master password is generated and rotated by RDS in Secrets Manager;
# Terraform never sees it and it never lands in state.

resource "aws_security_group" "db" {
  name        = "${var.name}-db"
  description = "PostgreSQL reachable only from EKS nodes"
  vpc_id      = module.vpc.vpc_id
}

resource "aws_vpc_security_group_ingress_rule" "db_from_nodes" {
  security_group_id            = aws_security_group.db.id
  referenced_security_group_id = module.eks.node_security_group_id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "API and migration pods (via node SG)"
}

resource "aws_db_parameter_group" "postgres" {
  name   = "${var.name}-pg17"
  family = "postgres17"

  # Reject unencrypted connections; the app connects with sslmode=require
  # (verify-full once the RDS CA bundle is mounted, see README).
  parameter {
    name  = "rds.force_ssl"
    value = "1"
  }
  parameter {
    name  = "log_min_duration_statement"
    value = "500"
  }
}

resource "aws_db_instance" "app" {
  for_each = var.environments

  identifier     = "${var.name}-${each.key}"
  engine         = "postgres"
  engine_version = "17"
  instance_class = each.value.db_instance_class

  db_name                     = "release_notes"
  username                    = "release_notes"
  manage_master_user_password = true

  allocated_storage     = each.value.db_allocated_gb
  max_allocated_storage = each.value.db_allocated_gb * 5
  storage_type          = "gp3"
  storage_encrypted     = true

  multi_az               = each.value.db_multi_az
  db_subnet_group_name   = module.vpc.database_subnet_group_name
  vpc_security_group_ids = [aws_security_group.db.id]
  parameter_group_name   = aws_db_parameter_group.postgres.name
  publicly_accessible    = false

  backup_retention_period    = each.key == "prod" ? 14 : 1
  backup_window              = "02:00-03:00"
  maintenance_window         = "sun:03:30-sun:04:30"
  auto_minor_version_upgrade = true
  copy_tags_to_snapshot      = true
  deletion_protection        = each.value.deletion_protection
  skip_final_snapshot        = !each.value.deletion_protection
  final_snapshot_identifier  = each.value.deletion_protection ? "${var.name}-${each.key}-final" : null
  # Not offered on the smallest burstable classes; on for everything larger.
  performance_insights_enabled = !can(regex("\\.(micro|small)$", each.value.db_instance_class))

  enabled_cloudwatch_logs_exports = ["postgresql"]
}
