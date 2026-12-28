# Security groups. Each tier only accepts traffic from the tier in front of it.

resource "aws_security_group" "app" {
  name        = "${var.name}-app"
  description = "Application containers"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-app-sg" }
}

# Containers may call out (private endpoints, NAT, database).
resource "aws_vpc_security_group_egress_rule" "app_all" {
  security_group_id = aws_security_group.app.id
  ip_protocol       = "-1"
  cidr_ipv4         = "0.0.0.0/0"
  description       = "Outbound from the application tier"
}

resource "aws_security_group" "database" {
  name        = "${var.name}-database"
  description = "PostgreSQL, reachable only from the application tier"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-database-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "database_from_app" {
  security_group_id            = aws_security_group.database.id
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 5432
  to_port                      = 5432
  description                  = "PostgreSQL from the application tier only"
}

resource "aws_security_group" "endpoints" {
  name        = "${var.name}-endpoints"
  description = "Private AWS service endpoints"
  vpc_id      = aws_vpc.main.id

  tags = { Name = "${var.name}-endpoints-sg" }
}

resource "aws_vpc_security_group_ingress_rule" "endpoints_from_app" {
  security_group_id            = aws_security_group.endpoints.id
  referenced_security_group_id = aws_security_group.app.id
  ip_protocol                  = "tcp"
  from_port                    = 443
  to_port                      = 443
  description                  = "HTTPS from the application tier only"
}
