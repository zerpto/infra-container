# Builds both base images. Run from this directory (paths here are relative to it):
#
#   cd infra.container && docker buildx bake          # TAG=1.0 docker buildx bake to change the tag
variable "TAG" {
  default = "dev"
}

group "default" {
  targets = ["builder", "runtime"]
}

target "builder" {
  context    = "."
  dockerfile = "Dockerfile"
  target     = "builder"
  tags       = ["zerpto/baseimg-builder:${TAG}"]
}

target "runtime" {
  context    = "."
  dockerfile = "Dockerfile"
  target     = "runtime"
  tags       = ["zerpto/baseimg-runtime:${TAG}"]
}
