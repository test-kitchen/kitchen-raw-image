require_relative "lib/kitchen/raw_image/version"

Gem::Specification.new do |spec|
  spec.name = "kitchen-raw-image"
  spec.version = Kitchen::RawImage::VERSION
  spec.summary = "Converge and package ARM64 Linux disk images with Test Kitchen"
  spec.authors = ["Dan Webb"]
  spec.homepage = "https://github.com/test-kitchen/kitchen-raw-image"
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.1"
  spec.files = Dir["lib/**/*", "helper/*", "README.md", "LICENSE"]
  spec.add_dependency "test-kitchen", ">= 4.3", "< 5"
end
