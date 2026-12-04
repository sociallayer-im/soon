class GroupPassInvitationDelivery < ApplicationRecord
  def self.enqueue_once!(group:, recipient:, ticket_ids:, message:)
    ticket_ids = ticket_ids.uniq.sort
    key = Digest::SHA256.hexdigest([group.id, recipient, ticket_ids].to_json)

    transaction do
      # The unique key serializes concurrent retries. GoodJob uses the same
      # database transaction, so enqueue failure rolls back the receipt.
      inserted = insert_all([{ delivery_key: key }], returning: [:delivery_key])
      next if inserted.rows.empty?
      next if previously_enqueued?(group.id, recipient, ticket_ids)

      job = GroupMailer.group_pass_invite(
        group_id: group.id, recipient: recipient, ticket_ids: ticket_ids, message: message
      ).deliver_later
      raise ActiveJob::EnqueueError, "Could not queue pass invitation" unless job
    end
  end

  def self.previously_enqueued?(group_id, recipient, ticket_ids)
    # Recognize successful or still queued mail from before receipts existed.
    GoodJob::Job.where(job_class: "MailDeliveryJob", error: nil)
      .where("serialized_params->'arguments'->>0 = ? AND serialized_params->'arguments'->>1 = ?", "GroupMailer", "group_pass_invite")
      .where("serialized_params #>> '{arguments,3,args,0,group_id}' = ?", group_id.to_s)
      .where("serialized_params #>> '{arguments,3,args,0,recipient}' = ?", recipient)
      .where("serialized_params #> '{arguments,3,args,0,ticket_ids}' @> ?::jsonb AND serialized_params #> '{arguments,3,args,0,ticket_ids}' <@ ?::jsonb",
        ticket_ids.to_json, ticket_ids.to_json).exists?
  end
  private_class_method :previously_enqueued?
end
