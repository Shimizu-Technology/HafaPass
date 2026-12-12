# frozen_string_literal: true

FactoryBot.define do
  factory :partner_stats_link do
    association :promoter
    event { promoter.event }
    association :created_by_user, factory: :user
    expires_at { 90.days.from_now }
  end
end
