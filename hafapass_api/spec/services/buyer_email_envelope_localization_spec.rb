require "rails_helper"

# Japanese copy here is stored in memory for the example only; committed target
# catalogs stay untouched until reviewed translations land.
RSpec.describe "Buyer email envelopes in the recorded buyer language" do
  let(:event) do
    create(:event, :published, title: "Sunset Fiesta", venue_name: "Tumon Bay", timezone: "Pacific/Guam",
      starts_at: Time.utc(2026, 11, 20, 9, 0))
  end
  let(:ticket_type) { create(:ticket_type, event: event, name: "General Admission") }
  let(:ja_order) { create(:order, event: event, locale: "ja", buyer_email: "kenji@example.com", reference: "HP-JA1") }

  before do
    with_locales_enabled(AppLocale::SUPPORTED, machine_translation: true)
    store_japanese_copy
  end

  after { I18n.reload! }

  def store_japanese_copy
    I18n.backend.eager_load! # load the committed files first so these test strings win
    I18n.backend.store_translations(:ja, emails: {
      formats: { event_datetime: "%{year}年%{month_name}%{day}日 %{meridiem}%{hour}:%{minute}（%{zone}）",
                 month_names: (1..12).map { |month| "#{month}月" }, am: "午前", pm: "午後", guam_time: "グアム時間" },
      order_recovery: {
        subject: "HåfaPassのご注文 %{reference}", list_subject: "HåfaPassのご注文（%{count}件）",
        title: "ご注文へのアクセス", heading: "ご注文を確認する", list_heading: "ご注文を確認する",
        intro: "注文%{reference}の最新の状況は下のリンクから確認できます。", cta: "注文を見る",
        # Blank (ideographic space) and placeholder-breaking strings must render in English.
        link_note: "　 ", list_order: "注文番号"
      },
      event_reminder: { subject: "リマインダー: %{event}", heading: "%{event}がまもなく始まります", view_event: "イベントを見る" },
      event_update: { subject: "イベントのお知らせ: %{event}", from: "%{organizer}より", view_event: "イベントを見る" },
      privacy: { challenge_subject: "プライバシーリクエストの確認", challenge_body: "確認コードは%{code}です。15分間有効です。",
                 complete_subject: "プライバシーリクエストが完了しました", deletion_done: "削除リクエストを処理しました。" },
      guest_list: { heading: "ゲストリストに登録されました" },
      alerts: { sender: "%{name}がHåfaPassから送信しました。", stop_event: "このイベントの通知を停止" },
      age_disclosure: { photo_id_notice: "入場には政府発行の写真付き身分証明書が必要です。" }
    })
    event.update_columns(translations: { "title" => { "ja" => "ja:Sunset Fiesta", "_digest" => Translatable.digest("Sunset Fiesta") } })
  end

  def payload_for(delivery)
    EmailService.prepare_delivery_payload(delivery)
  end

  def expect_clean(payload)
    text = payload.fetch("html") + payload.fetch("subject")
    expect(text).not_to match(/translation missing|translation_missing/i)
  end

  describe "order recovery" do
    it "renders one order in its locale with working guest links and English for blank strings" do
      GuestOrderAccess.issue!(ja_order)
      payload = payload_for(create(:message_delivery, order: ja_order, template: "order_recovery"))

      expect(payload.fetch("subject")).to eq("HåfaPassのご注文 HP-JA1")
      expect(payload.fetch("html")).to include('<html lang="ja">', "ご注文を確認する", "注文HP-JA1の最新の状況", "注文を見る",
        "This link works for at least 30 days.")
      expect(payload.fetch("html")).to match(%r{href="[^"]+/orders/#{ja_order.id}/confirmation#guest_token=[^"]+"})
      expect_clean(payload)
    end

    it "uses the shared locale for several orders and English when their locales differ" do
      second = create(:order, event: event, locale: "ja", buyer_email: "kenji@example.com", reference: "HP-JA2")
      delivery = create(:message_delivery, order: ja_order, template: "order_recovery",
        metadata: { order_ids: [ja_order.id, second.id] })
      payload = payload_for(delivery)

      expect(payload.fetch("subject")).to eq("HåfaPassのご注文（2件）")
      # The list label lost %{reference}, so it renders in English with the number intact.
      expect(payload.fetch("html")).to include('<html lang="ja">', "ja:Sunset Fiesta", "Order HP-JA1", "Order HP-JA2")
      expect_clean(payload)

      second.update_columns(locale: "en")
      payload = payload_for(create(:message_delivery, order: ja_order, template: "order_recovery",
        metadata: { order_ids: [ja_order.id, second.id] }))
      expect(payload.fetch("subject")).to eq("Access your HåfaPass orders (2)")
      expect(payload.fetch("html")).to include('<html lang="en">', "Sunset Fiesta", "Access your HåfaPass orders")
      expect(payload.fetch("html")).not_to include("ja:Sunset Fiesta", "注文")
    end

    it "falls back to English for a persisted ja order once ja is disabled" do
      with_locales_enabled(%w[en])
      payload = payload_for(create(:message_delivery, order: ja_order, template: "order_recovery"))

      expect(payload.fetch("subject")).to eq("Access your HåfaPass order HP-JA1")
      expect(payload.fetch("html")).to include('<html lang="en">', "Access your HåfaPass order", "View Order")
      expect(payload.fetch("html")).not_to include("注文")
    end
  end

  describe "event reminder" do
    let(:buyer) { create(:user, email: "kenji@example.com") }

    def reminder_payload
      reminder = EventReminder.create!(user: buyer, event: event, remind_at: 1.hour.ago, status: :pending)
      payload_for(MessageDelivery.create!(event: event, channel: "email", template: "event_reminder",
        recipient: buyer.email, status: :queued, metadata: { "event_reminder_id" => reminder.id }))
    end

    it "follows the account's order for the event and says Guam time in that language" do
      ja_order.update!(user: buyer)
      payload = reminder_payload

      expect(payload.fetch("subject")).to eq("リマインダー: ja:Sunset Fiesta")
      expect(payload.fetch("html")).to include('<html lang="ja">', "ja:Sunset Fiestaがまもなく始まります",
        "Tumon Bay", "2026年11月20日 午後7:00（グアム時間）", "イベントを見る", "/events/#{event.slug}")
      expect(payload.fetch("html")).not_to include("Guam time")
      expect_clean(payload)
    end

    it "stays English when the account has no order for the event" do
      payload = reminder_payload

      expect(payload.fetch("subject")).to eq("Reminder: Sunset Fiesta")
      expect(payload.fetch("html")).to include('<html lang="en">', "Sunset Fiesta is coming up",
        "November 20, 2026 at 7:00 PM Guam time")
    end
  end

  describe "event update" do
    let(:body) { "Doors open at 6 PM.\nBring sunscreen & water <3" }
    let(:update) do
      EventUpdate.create!(event: event, actor_user: create(:user), body: body, organizer_name: "Island Sounds LLC",
        recipient_count: 2, confirmation_key: SecureRandom.hex(8))
    end

    def update_payload(recipient)
      payload_for(create(:message_delivery, order: ja_order, event: event, template: "event_update", recipient: recipient,
        metadata: { event_update_id: update.id }))
    end

    it "localizes only the envelope for the buyer and sends the organizer's message as written" do
      payload = update_payload("Kenji@Example.com")

      expect(payload.fetch("subject")).to eq("イベントのお知らせ: ja:Sunset Fiesta")
      expect(payload.fetch("html")).to include('<html lang="ja">', "Island Sounds LLCより", "イベントを見る",
        %(<p lang="en">Doors open at 6 PM.<br>Bring sunscreen &amp; water &lt;3</p>), PublicSiteUrl.event(event))
      expect_clean(payload)
    end

    it "uses English for a ticket holder who is not the buyer" do
      payload = update_payload("friend@example.com")

      expect(payload.fetch("subject")).to eq("Event update: Sunset Fiesta")
      expect(payload.fetch("html")).to include('<html lang="en">', "From Island Sounds LLC", "Doors open at 6 PM.")
    end
  end

  describe "privacy request emails" do
    it "sends the code in the order buyer's language with the code unchanged" do
      request = PrivacyRequest.create!(kind: "deletion", order: ja_order, requester_email: ja_order.buyer_email)
      delivery = create(:message_delivery, order: ja_order, privacy_request: request,
        template: PrivacyRequest::GUEST_CHALLENGE_TEMPLATE, recipient: ja_order.buyer_email)
      delivery.preparing_outbound_payload = true

      payload = EmailService.send_guest_privacy_challenge(request, code: "482913", delivery: delivery)

      expect(payload.fetch("subject")).to eq("プライバシーリクエストの確認")
      expect(payload.fetch("html")).to include('<html lang="ja">', "確認コードは<strong>482913</strong>です。")
      expect_clean(payload)
    end

    it "confirms in the order's language and in English when the request has no buyer order" do
      request = PrivacyRequest.create!(kind: "deletion", order: ja_order, requester_email: ja_order.buyer_email,
        status: "completed")
      payload = payload_for(create(:message_delivery, order: ja_order, privacy_request: request,
        template: "privacy_request_confirmation", recipient: ja_order.buyer_email))
      expect(payload.fetch("subject")).to eq("プライバシーリクエストが完了しました")
      expect(payload.fetch("html")).to include('<html lang="ja">', "削除リクエストを処理しました。")

      user = create(:user, email: "account@example.com")
      account_request = PrivacyRequest.create!(kind: "deletion", user: user, requester_email: user.email, status: "completed")
      payload = payload_for(create(:message_delivery, order: ja_order, privacy_request: account_request,
        template: "privacy_request_confirmation", recipient: user.email))
      expect(payload.fetch("subject")).to eq("Your HåfaPass privacy request is complete")
      expect(payload.fetch("html")).to include('<html lang="en">', "We have processed your deletion request.")
    end

    it "localizes access export links and partial-completion privacy notices in the order language" do
      I18n.backend.store_translations(:ja, emails: { privacy: {
        access_ready: "データエクスポートの準備ができました。",
        download_export: "JSONエクスポートをダウンロード",
        partial_subject: "プライバシーリクエストの更新",
        partial_note: "一部の連携サービスでは引き続き対応が必要です。"
      } })
      access_request = PrivacyRequest.create!(kind: "access", order: ja_order, requester_email: ja_order.buyer_email,
        status: "completed")
      access_payload = payload_for(create(:message_delivery, order: ja_order, privacy_request: access_request,
        template: "privacy_request_confirmation", recipient: ja_order.buyer_email))
      expect(access_payload.fetch("html")).to include('<html lang="ja">', "データエクスポートの準備ができました。",
        "JSONエクスポートをダウンロード", "/api/v1/privacy_export?token=")

      partial_request = PrivacyRequest.create!(kind: "deletion", order: ja_order, requester_email: ja_order.buyer_email,
        status: "partially_completed")
      partial_payload = payload_for(create(:message_delivery, order: ja_order, privacy_request: partial_request,
        template: "privacy_request_confirmation", recipient: ja_order.buyer_email))
      expect(partial_payload.fetch("subject")).to eq("プライバシーリクエストの更新")
      expect(partial_payload.fetch("html")).to include('<html lang="ja">', "一部の連携サービスでは引き続き対応が必要です。")
    end
  end

  it "keeps platform confirmation and audience mailings in English even under an ambient :ja thread locale" do
    I18n.backend.store_translations(:ja, emails: { alerts: {
      confirm_subject: "アラート確認",
      confirm_title: "確認する",
      confirm_intro: "イベント通知を確認してください。",
      confirm_expiry: "期限があります。",
      sender: "%{name}より",
      unsubscribe: "配信停止",
      preferences: "メール設定"
    } })

    I18n.with_locale(:ja) do
      subscriber = PlatformSubscriber.create!(email: "alert-buyer@example.com", source: "footer")
      confirm_delivery = create(:message_delivery, order: nil, platform_subscriber: subscriber,
        template: "platform_confirmation", recipient: subscriber.email, metadata: { token: "tok-123" })
      confirm_payload = payload_for(confirm_delivery)
      expect(confirm_payload.fetch("subject")).to eq("Confirm your HåfaPass event alerts")
      expect(confirm_payload.fetch("html")).to include('<html lang="en">', "Confirm event alerts")
      expect(confirm_payload.fetch("html")).not_to include("アラート確認")

      admin = create(:user, role: :admin)
      mailing = AudienceMailing.create!(created_by: admin, subject: "Upcoming show", body: "See you Friday!",
        audience: "platform", status: "scheduled", scheduled_at: Time.current)
      mailing_delivery = create(:message_delivery, order: nil, audience_mailing: mailing,
        template: "audience_mailing", recipient: "marketing-buyer@example.com",
        metadata: { subject: "Upcoming show", body: "See you Friday!", organizer_name: "Island Sounds LLC", mailing_address: "Tumon, GU" })
      mailing_payload = payload_for(mailing_delivery)
      expect(mailing_payload.fetch("html")).to include('<html lang="en">', "Unsubscribe", "Email preferences")
      expect(mailing_payload.fetch("html")).not_to include("配信停止")
    end
  end

  it "keeps staff-added guest list emails in English" do
    entry = GuestListEntry.create!(event: event, ticket_type: ticket_type, guest_name: "Ana Cruz",
      guest_email: "ana@example.com", quantity: 2)
    payload = payload_for(create(:message_delivery, order: nil, event: event, template: "guest_list",
      recipient: entry.guest_email, metadata: { guest_list_entry_id: entry.id }))

    expect(payload.fetch("subject")).to eq("You're on the Guest List - Sunset Fiesta")
    expect(payload.fetch("html")).to include('<html lang="en">', "You&#39;re on the Guest List!", "Ana Cruz, you&#39;ve been added",
      "General Admission x 2", "Tumon Bay", "November 20, 2026 at 7:00 PM Guam time")
    expect(payload.fetch("html")).not_to include("ゲストリスト")
  end

  it "writes the waitlist footer in the entry's language around the organizer's own name" do
    event.organization.update_columns(name: "Island Sounds LLC")
    entry = create(:waitlist_entry, event: event, locale: "ja", notified_at: Time.current)
    delivery = EmailService.send_waitlist_notification_async(entry)

    html = payload_for(delivery).fetch("html")

    expect(html).to include('<html lang="ja">', "Island Sounds LLCがHåfaPassから送信しました。", "このイベントの通知を停止",
      "Email preferences")
  end

  describe "rendering helpers" do
    it "shows standard age notices in the email language and any other recorded notice as stored" do
      I18n.with_locale(:ja) do
        expect(EmailService.send(:age_policy_notice, AgeRestrictions::Presenter::PHOTO_ID_NOTICE))
          .to eq("入場には政府発行の写真付き身分証明書が必要です。")
        expect(EmailService.send(:age_policy_notice, AgeRestrictions::Presenter::NO_REFUND_NOTICE))
          .to eq(AgeRestrictions::Presenter::NO_REFUND_NOTICE)
        expect(EmailService.send(:age_policy_notice, "Custom organizer note")).to eq("Custom organizer note")
      end
    end

    it "keeps the English age notices identical to the presenter's recorded text" do
      expect(I18n.t("emails.age_disclosure.photo_id_notice", locale: :en)).to eq(AgeRestrictions::Presenter::PHOTO_ID_NOTICE)
      expect(I18n.t("emails.age_disclosure.no_refund_notice", locale: :en)).to eq(AgeRestrictions::Presenter::NO_REFUND_NOTICE)
    end

    it "falls back to English for missing, blank and placeholder-breaking translations" do
      I18n.backend.store_translations(:ja, emails: { guest_list: { intro: "%{name}" * 2, entry: "  " } })

      I18n.with_locale(:ja) do
        expect(EmailService.send(:t, "guest_list.quantity", ticket_type: "GA", quantity: 2)).to eq("GA x 2")
        expect(EmailService.send(:t, "guest_list.entry")).to eq("Present your name at the door for entry. No ticket purchase required.")
        expect(EmailService.send(:t, "guest_list.intro", name: "Ana")).to eq("Ana, you've been added to the guest list for:")
        expect(EmailService.send(:t, "guest_list.heading")).to eq("ゲストリストに登録されました")
        expect(EmailService.send(:t, "formats.month_names").first).to eq("1月")
      end
    end
  end
end
