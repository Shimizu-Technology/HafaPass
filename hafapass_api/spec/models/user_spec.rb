require 'rails_helper'

RSpec.describe User, type: :model do
  include ActiveSupport::Testing::TimeHelpers

  describe "validations" do
    it "is valid with valid attributes" do
      user = build(:user)
      expect(user).to be_valid
    end

    it "requires clerk_id" do
      user = build(:user, clerk_id: nil)
      expect(user).not_to be_valid
      expect(user.errors[:clerk_id]).to include("can't be blank")
    end

    it "requires clerk_id to be unique" do
      create(:user, clerk_id: "clerk_unique_1")
      user = build(:user, clerk_id: "clerk_unique_1")
      expect(user).not_to be_valid
      expect(user.errors[:clerk_id]).to include("has already been taken")
    end
  end

  describe "role enum" do
    it "defaults to attendee" do
      user = User.new
      expect(user.attendee?).to be true
    end

    it "can be set to organizer" do
      user = build(:user, :organizer)
      expect(user.organizer?).to be true
    end

    it "can be set to admin" do
      user = build(:user, :admin)
      expect(user.admin?).to be true
    end

    it "provides role query methods" do
      user = create(:user, role: :attendee)
      expect(user.attendee?).to be true
      expect(user.organizer?).to be false
      expect(user.admin?).to be false
      expect(user.admin_since).to be_nil
    end

    it "tracks admin_since across creation, promotion, unrelated updates, demotion, and re-promotion" do
      start_time = Time.current.change(usec: 0) - 2.hours
      travel_to(start_time) do
        user = create(:user, role: :attendee)
        expect(user.admin_since).to be_nil

        travel_to(start_time + 15.minutes)
        user.update!(role: :admin)
        expect(user.reload.admin_since).to eq(start_time + 15.minutes)

        travel_to(start_time + 30.minutes)
        user.update!(first_name: "Updated")
        expect(user.reload.admin_since).to eq(start_time + 15.minutes)

        travel_to(start_time + 45.minutes)
        user.update!(role: :support)
        expect(user.reload.admin_since).to be_nil

        travel_to(start_time + 60.minutes)
        user.update!(role: :admin)
        expect(user.reload.admin_since).to eq(start_time + 60.minutes)
      end
    end
  end

  describe "associations" do
    it "has one organizer_profile" do
      user = create(:user, :organizer)
      profile = create(:organizer_profile, user: user)
      expect(user.reload.organizer_profile).to eq(profile)
    end

    it "has many orders" do
      user = create(:user)
      event = create(:event, :published)
      order = create(:order, user: user, event: event)
      expect(user.orders).to include(order)
    end

    it "protects an organization's ownership history when deletion is attempted" do
      user = create(:user, :organizer)
      create(:organizer_profile, user: user)
      expect { user.destroy }.not_to change(OrganizerProfile, :count)
      expect(user).to be_persisted
    end

    it "nullifies orders when destroyed" do
      user = create(:user)
      event = create(:event, :published)
      order = create(:order, user: user, event: event)
      user.destroy
      expect(order.reload.user_id).to be_nil
    end
  end
end
