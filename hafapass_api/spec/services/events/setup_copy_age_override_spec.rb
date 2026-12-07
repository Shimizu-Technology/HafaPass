# frozen_string_literal: true

require "rails_helper"

RSpec.describe "Events::SetupCopy copies age_restriction_override" do
  let(:organizer) { create(:organizer_profile) }
  let(:source_event) do
    create(:event, :published, organizer_profile: organizer,
      starts_at: 1.week.from_now, ends_at: 1.week.from_now + 5.hours)
  end

  it "copies age_restriction_override from the source ticket type" do
    type = create(:ticket_type, event: source_event, age_restriction_override: 2)

    copy_service = Events::SetupCopy.new(source_event)
    dest = copy_service.call(
      title: "Copy Event",
      starts_at: 2.weeks.from_now,
      ends_at: 2.weeks.from_now + 5.hours,
      timezone: "Pacific/Guam"
    )

    expect(dest).to be_persisted
    copied_type = dest.ticket_types.find_by(name: type.name)
    expect(copied_type).to be_present
    expect(copied_type.age_restriction_override).to eq(2)
  end

  it "copies nil override when source has no override" do
    type = create(:ticket_type, event: source_event, age_restriction_override: nil)

    copy_service = Events::SetupCopy.new(source_event)
    dest = copy_service.call(
      title: "Copy Event",
      starts_at: 2.weeks.from_now,
      ends_at: 2.weeks.from_now + 5.hours,
      timezone: "Pacific/Guam"
    )

    copied_type = dest.ticket_types.find_by(name: type.name)
    expect(copied_type.age_restriction_override).to be_nil
  end
end
