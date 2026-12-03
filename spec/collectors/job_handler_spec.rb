# frozen_string_literal: true

require "spec_helper"

RSpec.describe WsmClient::Collectors::JobHandler do
  def name_of(handler) = described_class.job_class(handler)

  it "names ActiveJob jobs by job_class" do
    handler = <<~YAML
      --- !ruby/object:ActiveJob::QueueAdapters::DelayedJobAdapter::JobWrapper
      job_data:
        job_class: Billing::InvoiceJob
        job_id: 0b6f1a4e-6b6c-4d4e-9b4e-3c2f3f5a6b7c
        queue_name: default
        arguments:
        - 42
    YAML
    expect(name_of(handler)).to eq("Billing::InvoiceJob")
  end

  it "names deliver_later mails by mailer and action" do
    handler = <<~YAML
      --- !ruby/object:ActiveJob::QueueAdapters::DelayedJobAdapter::JobWrapper
      job_data:
        job_class: ActionMailer::MailDeliveryJob
        queue_name: mailers
        arguments:
        - UserMailer
        - welcome
        - deliver_now
    YAML
    expect(name_of(handler)).to eq("UserMailer.welcome")
  end

  it "names .delay calls on records as Class#method" do
    handler = <<~YAML
      --- !ruby/object:Delayed::PerformableMethod
      object: !ruby/ActiveRecord:User
        attributes:
          id: 7
      method_name: :send_reminder
      args: []
    YAML
    expect(name_of(handler)).to eq("User#send_reminder")
  end

  it "names .delay calls on classes and mailers as Class.method" do
    method_handler = "--- !ruby/object:Delayed::PerformableMethod\nobject: !ruby/class 'Report'\nmethod_name: :rebuild!\nargs: []\n"
    mailer_handler = "--- !ruby/object:Delayed::PerformableMailer\nobject: !ruby/class 'UserMailer'\nmethod_name: :digest\nargs:\n- 3\n"

    expect(name_of(method_handler)).to eq("Report.rebuild!")
    expect(name_of(mailer_handler)).to eq("UserMailer.digest")
  end

  it "names struct and plain object jobs by their class" do
    expect(name_of("--- !ruby/struct:NewsletterJob\nissue_id: 3\n")).to eq("NewsletterJob")
    expect(name_of("--- !ruby/object:Imports::CsvJob\npath: x.csv\n")).to eq("Imports::CsvJob")
  end

  it "never loads the YAML and falls back to Unknown" do
    expect(YAML).not_to receive(:load) if defined?(YAML)
    expect(name_of("--- !ruby/object:Gem::Installer\ni: x\n")).to eq("Gem::Installer")
    expect(name_of("garbage")).to eq("Unknown")
    expect(name_of(nil)).to eq("Unknown")
  end
end
