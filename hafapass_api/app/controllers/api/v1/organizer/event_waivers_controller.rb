# frozen_string_literal: true

class Api::V1::Organizer::EventWaiversController < Api::V1::Organizer::EventResourcesController
  def index
    render json: { event_waivers: event.event_waivers.order(:id).map { |item| serialize(item) } }
  end

  def create
    item = nil
    EventWaiver.transaction do
      event.organization.lock!("FOR KEY SHARE")
      event.lock!("FOR NO KEY UPDATE")
      item = event.event_waivers.build(record_params)
      raise ActiveRecord::Rollback unless item.save
    end
    if item.persisted?
      render json: serialize(item), status: :created
    else
      render json: { errors: item.errors.full_messages }, status: :unprocessable_entity
    end
  end

  def update
    item = nil
    saved = false
    EventWaiver.transaction do
      event.organization.lock!("FOR KEY SHARE")
      event.lock!("FOR NO KEY UPDATE")
      item = event.event_waivers.lock.find(params[:id])
      item.assign_attributes(record_params)
      saved = item.save
      raise ActiveRecord::Rollback unless saved
    end
    if saved
      render json: serialize(item), status: :ok
    else
      render json: { errors: item.errors.full_messages }, status: :unprocessable_entity
    end
  end

  def destroy
    destroy_record(event.event_waivers.find(params[:id]))
  end

  private

  def record_params
    params.permit(:title, :body, :version, :required, :active, :collect_minor_age_mode, ticket_type_ids: [])
  end

  def serialize(item)
    item.as_json(only: [:id, :title, :body, :version, :content_digest, :required, :active, :ticket_type_ids, :collect_minor_age_mode])
  end
end
