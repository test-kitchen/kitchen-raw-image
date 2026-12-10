# frozen_string_literal: true

require "kitchen/provisioner/shell"

module Kitchen
  module Provisioner
    class RawImage < Kitchen::Provisioner::Shell
      plugin_version "0.1.0"
      kitchen_provisioner_api_version 2
      default_config :root_path, "/run/kitchen/work"
      default_config :sudo, false

      def call(state)
        driver = instance.driver
        driver.with_instance_lifecycle do
          directory = driver.work_directory(state)
          marker = File.join(directory, "converged")
          FileUtils.rm_f(marker)
          super
          File.write(marker, "")
        end
      end
    end
  end
end
