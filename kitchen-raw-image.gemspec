Gem::Specification.new do |spec|
  spec.name = "kitchen-raw-image"
  spec.version = "0.1.0"
  spec.summary = "Converge and package ARM64 Linux disk images with Test Kitchen"
  spec.authors = ["Test Kitchen contributors"]
  spec.license = "Apache-2.0"
  spec.required_ruby_version = ">= 3.1"
  spec.files = Dir["lib/**/*", "helper/*", "README.md", "LICENSE"]
  spec.add_dependency "test-kitchen", ">= 4.3", "< 5"
end
