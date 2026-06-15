# -----------------------------------------------------------------------------
# Open WebUI — Optional Chat UI
# -----------------------------------------------------------------------------
# Deploys Open WebUI as a lightweight chat playground
# that connects to FortiAIGate's Core AI Gateway.
#
# Served at /chat on the same ALB as FortiAIGate (ingress managed by Helm chart).
# Disabled by default — set enable_chat_ui = true in terraform.tfvars.
# -----------------------------------------------------------------------------

# Store the API key in a Kubernetes Secret (not in plaintext in source code)
resource "kubernetes_secret" "chat_ui" {
  count = var.enable_chat_ui ? 1 : 0

  metadata {
    name      = "chat-ui-secret"
    namespace = var.fortiaigate_namespace
  }

  data = {
    openai-api-key = var.open_ai_key
  }
}

resource "kubernetes_deployment" "chat_ui" {
  count = var.enable_chat_ui ? 1 : 0

  metadata {
    name      = "chat-ui"
    namespace = var.fortiaigate_namespace
    labels = {
      app = "chat-ui"
    }
  }

  spec {
    replicas = 1

    selector {
      match_labels = {
        app = "chat-ui"
      }
    }

    template {
      metadata {
        labels = {
          app = "chat-ui"
        }
      }

      spec {
        container {
          name  = "chat-ui"
          image = "ghcr.io/open-webui/open-webui:${var.chat_ui_image_tag}"

          port {
            container_port = 8080
          }

          # FortiAIGate API endpoint (internal cluster URL)
          env {
            name  = "OPENAI_API_BASE_URL"
            value = var.base_url
          }

          # API key from Secret (not hardcoded)
          env {
            name = "OPENAI_API_KEY"
            value_from {
              secret_key_ref {
                name = kubernetes_secret.chat_ui[0].metadata[0].name
                key  = "openai-api-key"
              }
            }
          }

          # Disable Open WebUI's own auth — FortiAIGate handles auth
          env {
            name  = "WEBUI_AUTH"
            value = "false"
          }

          # Secret key for session encryption (generate a random one)
          env {
            name  = "WEBUI_SECRET_KEY"
            value = "fortiaigate-open-webui-secret-key-change-me"
          }

          # Data persistence
          env {
            name  = "DATA_DIR"
            value = "/app/data"
          }

          resources {
            requests = {
              cpu    = "100m"
              memory = "256Mi"
            }
            limits = {
              cpu    = "1000m"
              memory = "2Gi"
            }
          }

          volume_mount {
            name       = "data"
            mount_path = "/app/data"
          }

          readiness_probe {
            http_get {
              path = "/"
              port = 8080
            }
            initial_delay_seconds = 15
            period_seconds        = 10
          }
        }

        volume {
          name = "data"
          empty_dir {
            medium     = ""
            size_limit = "5Gi"
          }
        }
      }
    }
  }
}

resource "kubernetes_service" "chat_ui" {
  count = var.enable_chat_ui ? 1 : 0

  metadata {
    name      = "chat-ui"
    namespace = var.fortiaigate_namespace
  }

  spec {
    selector = {
      app = "chat-ui"
    }

    port {
      port        = 8080
      target_port = 8080
    }

    type = "ClusterIP"
  }
}

# Separate ALB for Chat UI — required because FortiAIGate backends use HTTPS
# but Open WebUI serves HTTP. ALB doesn't support per-path backend protocol.
resource "kubernetes_ingress_v1" "chat_ui" {
  count = var.enable_chat_ui ? 1 : 0

  metadata {
    name      = "chat-ui-ingress"
    namespace = var.fortiaigate_namespace
    annotations = {
      "kubernetes.io/ingress.class"                  = "alb"
      "alb.ingress.kubernetes.io/scheme"             = "internet-facing"
      "alb.ingress.kubernetes.io/target-type"        = "ip"
      "alb.ingress.kubernetes.io/listen-ports"       = jsonencode([{ "HTTP" = 80 }])
    }
  }

  spec {
    ingress_class_name = "alb"

    rule {
      http {
        path {
          path      = "/"
          path_type = "Prefix"

          backend {
            service {
              name = "chat-ui"
              port {
                number = 8080
              }
            }
          }
        }
      }
    }
  }
}
