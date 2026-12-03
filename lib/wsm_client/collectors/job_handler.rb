# frozen_string_literal: true

module WsmClient
  module Collectors
    # Reads a readable job name out of a delayed_job `handler` column (YAML) with plain
    # string matching. The YAML is never loaded, so no application objects are built
    # and nothing in the handler (arguments, records) leaves the server.
    #
    #   ActiveJob                          -> "InvoiceJob"
    #   ActionMailer deliver_later         -> "UserMailer.welcome"
    #   record.delay.send_reminder         -> "User#send_reminder"
    #   User.delay.cleanup / mailer.delay  -> "User.cleanup"
    #   Struct / plain object jobs         -> "NewsletterJob"
    module JobHandler
      UNKNOWN = "Unknown"
      CONSTANT = /[A-Z][A-Za-z0-9_]*(?:::[A-Z][A-Za-z0-9_]*)*/
      METHOD = /[a-z_][A-Za-z0-9_]*[!?]?/
      MAILER_JOBS = %w[ActionMailer::MailDeliveryJob ActionMailer::DeliveryJob ActionMailer::Parameterized::DeliveryJob].freeze
      PERFORMABLE = /\A(?:Delayed::PerformableMethod|Delayed::PerformableMailer)\z/

      module_function

      def job_class(handler)
        text = handler.to_s
        return UNKNOWN if text.empty?

        active_job_name(text) || performable_name(text) || top_level_name(text) || UNKNOWN
      rescue StandardError
        UNKNOWN
      end

      def active_job_name(text)
        job = text[/^\s*job_class:\s*["']?(#{CONSTANT})["']?\s*$/, 1]
        return nil unless job
        return job unless MAILER_JOBS.include?(job)

        mailer, action = text.match(/^\s*arguments:\s*\n\s*-\s*["']?(#{CONSTANT})["']?\s*\n\s*-\s*["']?(#{METHOD})["']?\s*$/)&.captures
        mailer && action ? "#{mailer}.#{action}" : job
      end

      def performable_name(text)
        top = top_level_name(text)
        return nil unless top&.match?(PERFORMABLE)

        method_name = text[/^\s*method_name:\s*:?["']?(#{METHOD})["']?\s*$/, 1]
        object = text[/^\s*object:\s*(.+)$/, 1].to_s

        if (klass = object[%r{!ruby/class\s+["']?(#{CONSTANT})["']?}, 1])
          method_name ? "#{klass}.#{method_name}" : klass
        elsif (klass = object[%r{!ruby/(?:ActiveRecord|object|struct|Mongoid):(#{CONSTANT})}, 1])
          method_name ? "#{klass}##{method_name}" : klass
        else
          method_name ? "#{top}(#{method_name})" : top
        end
      end

      def top_level_name(text)
        text[%r{\A\s*---\s*!ruby/(?:object|struct|ActiveRecord):(#{CONSTANT})}, 1]
      end
    end
  end
end
