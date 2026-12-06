# frozen_string_literal: true

class RosterCommitRunJob < ApplicationJob
  queue_as :default
  self.log_arguments = false

  retry_on ActiveRecord::Deadlocked, ActiveRecord::SerializationFailure, wait: :polynomially_longer, attempts: 5

  def perform(run_id)
    RosterImports::CommitWorker.call(run_id: run_id)
  end
end
