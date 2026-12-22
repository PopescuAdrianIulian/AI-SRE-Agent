variable "name" {
  type = string
}

variable "vpc_id" {
  type = string
}
variable "subnet_ids" {
  type = list(string)
}

variable "image_repository" {
  type = string
}

variable "image_tag" {
  type = string
}

variable "instance_profile" {
  type = string
}