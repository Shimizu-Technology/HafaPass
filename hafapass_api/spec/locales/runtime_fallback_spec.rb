# frozen_string_literal: true

require "rails_helper"
require "pdf/reader"
require "tmpdir"

RSpec.describe "API runtime locale fallback" do
  let(:target_locales) { %w[ja ko zh zh-Hant tl pt] }
  let(:email_loader) { Rails.root.join("config/locales/emails.rb") }
  let(:english_email_source) { Rails.root.join("config/email_locales/en.yml") }
  let(:english_ticket_docs_source) { Rails.root.join("config/locales/ticket_documents.en.yml") }

  def build_isolated_backend(*paths)
    backend = I18n::Backend::Simple.new
    backend.extend(I18n::Backend::Fallbacks)
    # Mark initialized so translate/localize uses only the isolated fixture files,
    # never auto-loading the global Rails I18n.load_path.
    backend.instance_variable_set(:@initialized, true)
    backend.load_translations(*paths) if paths.any?
    backend
  end

  def with_isolated_i18n_load_path(paths)
    original_load_path = I18n.load_path.dup
    I18n.load_path = paths
    I18n.reload!
    yield
  ensure
    I18n.load_path = original_load_path
    I18n.reload!
  end

  describe "I18n.fallbacks routing" do
    it "falls back directly to English for all six target locales without leaking zh into zh-Hant" do
      target_locales.each do |locale|
        expect(I18n.fallbacks[locale.to_sym]).to eq([locale.to_sym, :en])
      end

      I18n.reload!
      expect(I18n.fallbacks[:"zh-Hant"]).to eq([:"zh-Hant", :en])
    end
  end

  describe "email locale loading (config/locales/emails.rb)" do
    let(:synthetic_english_emails) do
      {
        "emails" => {
          "greeting" => "Hello %{name}",
          "heading" => "Your tickets are confirmed!",
          "formats" => {
            "month_names" => %w[Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec]
          }
        }
      }
    end

    def evaluate_email_loader(root)
      eval(File.read(email_loader), binding, File.join(root, "locales/emails.rb")) # rubocop:disable Security/Eval
    end

    it "returns English cleanly for all six locales when target files are missing" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        File.write(File.join(root, "email_locales/en.yml"), synthetic_english_emails.to_yaml)

        data = evaluate_email_loader(root)
        backend = build_isolated_backend
        data.each { |locale, translations| backend.store_translations(locale, translations) }

        target_locales.each do |locale|
          expect(backend.translate(locale.to_sym, "emails.greeting", name: "Ana")).to eq("Hello Ana")
          expect(backend.translate(locale.to_sym, "emails.heading")).to eq("Your tickets are confirmed!")
          expect(backend.translate(locale.to_sym, "emails.formats.month_names")).to eq(synthetic_english_emails.dig("emails", "formats", "month_names"))
        end
      end
    end

    it "returns English cleanly for all six locales when target files are empty, blank, or malformed" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        File.write(File.join(root, "email_locales/en.yml"), synthetic_english_emails.to_yaml)

        # Cover 0-byte, comment-only, empty mapping, blank string/array, non-hash root, and syntax error.
        File.write(File.join(root, "email_locales/ja.yml"), "")
        File.write(File.join(root, "email_locales/ko.yml"), "# comment only\n")
        File.write(File.join(root, "email_locales/zh.yml"), "{}\n")
        File.write(File.join(root, "email_locales/zh-Hant.yml"), {
          "emails" => {
            "greeting" => "",
            "heading" => "   ",
            "formats" => { "month_names" => ["", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"] }
          }
        }.to_yaml)
        File.write(File.join(root, "email_locales/tl.yml"), "not-a-hash\n")
        File.write(File.join(root, "email_locales/pt.yml"), "emails: [broken: yaml\n")

        data = evaluate_email_loader(root)
        backend = build_isolated_backend
        data.each { |locale, translations| backend.store_translations(locale, translations) }

        target_locales.each do |locale|
          expect(backend.translate(locale.to_sym, "emails.greeting", name: "Ana")).to eq("Hello Ana")
          expect(backend.translate(locale.to_sym, "emails.heading")).to eq("Your tickets are confirmed!")
          expect(backend.translate(locale.to_sym, "emails.formats.month_names").first).to eq("Jan")
        end
      end
    end

    it "falls back from zh-Hant to English even when zh has synthetic translations" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        File.write(File.join(root, "email_locales/en.yml"), synthetic_english_emails.to_yaml)
        File.write(File.join(root, "email_locales/zh.yml"), {
          "emails" => { "heading" => "ZH_SYNTHETIC_HEADING" }
        }.to_yaml)

        data = evaluate_email_loader(root)
        backend = build_isolated_backend
        data.each { |locale, translations| backend.store_translations(locale, translations) }

        expect(backend.translate(:zh, "emails.heading")).to eq("ZH_SYNTHETIC_HEADING")
        expect(backend.translate(:"zh-Hant", "emails.heading")).to eq("Your tickets are confirmed!")
      end
    end

    it "rejects escaped, duplicate, mismatched, and reserved interpolation placeholders" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        en_data = {
          "emails" => {
            "greeting" => "Hello %{name}",
            "heading" => "Your tickets are confirmed!",
            "receipt" => {
              "seller_line" => "Sold by %{seller} · Tickets by %{service}"
            },
            "order_confirmation" => {
              "seller_disclosure" => "Event seller: %{seller}. Ticketing service: %{service}, operated by %{operator}."
            }
          }
        }
        File.write(File.join(root, "email_locales/en.yml"), en_data.to_yaml)
        File.write(File.join(root, "email_locales/ja.yml"), {
          "emails" => {
            "greeting" => "SYN %%%{scope} %{name}",
            "heading" => "SYN %{scope}",
            "receipt" => {
              "seller_line" => "SYN %%{seller} / %{service}"
            },
            "order_confirmation" => {
              "seller_disclosure" => "SYN %%{seller} / %{service} / %{operator}"
            }
          }
        }.to_yaml)
        File.write(File.join(root, "email_locales/ko.yml"), {
          "emails" => {
            "greeting" => "SYN %{default}",
            "heading" => "SYN %{object}",
            "receipt" => {
              "seller_line" => "SYN %{seller} %{seller} / %{service}"
            },
            "order_confirmation" => {
              "seller_disclosure" => "SYN %{operator} / %{service} / %{seller}"
            }
          }
        }.to_yaml)

        data = evaluate_email_loader(root)
        backend = build_isolated_backend
        data.each { |locale, translations| backend.store_translations(locale, translations) }

        expect(backend.translate(:ja, "emails.greeting", name: "Ana")).to eq("Hello Ana")
        expect(backend.translate(:ja, "emails.heading")).to eq("Your tickets are confirmed!")
        expect(backend.translate(:ja, "emails.receipt.seller_line", seller: "Island Promoters", service: "HåfaPass"))
          .to eq("Sold by Island Promoters · Tickets by HåfaPass")
        expect(
          backend.translate(:ja, "emails.order_confirmation.seller_disclosure",
            seller: "Island Promoters", service: "HåfaPass", operator: "Shimizu Technology")
        ).to eq("Event seller: Island Promoters. Ticketing service: HåfaPass, operated by Shimizu Technology.")

        expect(backend.translate(:ko, "emails.greeting", name: "Ana")).to eq("Hello Ana")
        expect(backend.translate(:ko, "emails.heading")).to eq("Your tickets are confirmed!")
        expect(backend.translate(:ko, "emails.receipt.seller_line", seller: "Island Promoters", service: "HåfaPass"))
          .to eq("Sold by Island Promoters · Tickets by HåfaPass")
        expect(
          backend.translate(:ko, "emails.order_confirmation.seller_disclosure",
            seller: "Island Promoters", service: "HåfaPass", operator: "Shimizu Technology")
        ).to eq("SYN Shimizu Technology / HåfaPass / Island Promoters")
      end
    end
  end

  describe "document and receipt date YAML loading" do
    it "returns English cleanly for all six locales when ticket_documents target files are missing, empty, blank, or unavailable" do
      Dir.mktmpdir do |dir|
        english_path = File.join(dir, "ticket_documents.en.yml")
        FileUtils.cp(english_ticket_docs_source, english_path)

        # Missing target files
        missing_backend = build_isolated_backend(english_path)
        target_locales.each do |locale|
          expect(missing_backend.translate(locale.to_sym, "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
          expect(missing_backend.translate(locale.to_sym, "ticket_documents.wallet.valid")).to eq("Valid")
        end

        # Empty, comment-only, empty hash, blank values, non-hash root, malformed YAML, and missing path on disk
        files = {
          "ticket_documents.ja.yml" => "",
          "ticket_documents.ko.yml" => "# empty target\n",
          "ticket_documents.zh.yml" => "zh: {}\n",
          "ticket_documents.zh-Hant.yml" => {
            "zh-Hant" => {
              "ticket_documents" => {
                "pdf" => { "production_title" => "", "rehearsal_title" => "   " },
                "wallet" => { "valid" => "" }
              }
            }
          }.to_yaml,
          "ticket_documents.tl.yml" => "tl:\n  ticket_documents: [broken\n",
          "ticket_documents.pt.yml" => "just-a-string\n"
        }
        paths = [english_path] + files.map do |name, body|
          path = File.join(dir, name)
          File.write(path, body)
          path
        end

        backend = build_isolated_backend(*paths)
        target_locales.each do |locale|
          expect(backend.translate(locale.to_sym, "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
          expect(backend.translate(locale.to_sym, "ticket_documents.pdf.rehearsal_title")).to eq("TEST TICKET - REHEARSAL ONLY")
          expect(backend.translate(locale.to_sym, "ticket_documents.wallet.valid")).to eq("Valid")
        end

        # Unreadable/missing target file path in load_path
        missing_target = File.join(dir, "ticket_documents.ja.yml")
        File.delete(missing_target)
        unavailable_backend = build_isolated_backend(english_path, missing_target)
        expect(unavailable_backend.translate(:ja, "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
        expect(unavailable_backend.translate(:ja, "ticket_documents.wallet.valid")).to eq("Valid")
      end
    end

    it "keeps English source YAML strict while sanitizing blank target entries in receipt_dates.yml" do
      Dir.mktmpdir do |dir|
        broken_en = File.join(dir, "ticket_documents.en.yml")
        File.write(broken_en, "")
        expect { build_isolated_backend(broken_en) }.to raise_error(I18n::InvalidLocaleData)

        receipt_dates = File.join(dir, "receipt_dates.yml")
        File.write(receipt_dates, {
          "en" => { "time" => { "formats" => { "receipt" => "%B %-d, %Y %-I:%M %p %Z" } } },
          "ja" => { "time" => { "formats" => { "receipt" => "" } } },
          "zh" => { "time" => { "formats" => { "receipt" => "ZH_SYNTHETIC_%Y" } } },
          "zh-Hant" => { "time" => { "formats" => { "receipt" => "   " } } }
        }.to_yaml)

        base_paths = I18n.load_path.reject { |path| path.to_s.start_with?(Rails.root.join("config/locales").to_s) }
        sample_time = Time.utc(2026, 11, 20, 9, 0)
        with_isolated_i18n_load_path(base_paths + [receipt_dates]) do
          expect(I18n.l(sample_time, format: :receipt, locale: :ja)).to eq("November 20, 2026 9:00 AM UTC")
          expect(I18n.l(sample_time, format: :receipt, locale: :zh)).to eq("ZH_SYNTHETIC_2026")
          expect(I18n.l(sample_time, format: :receipt, locale: :"zh-Hant")).to eq("November 20, 2026 9:00 AM UTC")
          expect(I18n.l(sample_time, format: :receipt, locale: :pt)).to eq("November 20, 2026 9:00 AM UTC")
        end
      end
    end

    it "does not leak zh ticket_documents entries into zh-Hant when zh-Hant is missing or empty" do
      Dir.mktmpdir do |dir|
        english_path = File.join(dir, "ticket_documents.en.yml")
        FileUtils.cp(english_ticket_docs_source, english_path)
        zh_path = File.join(dir, "ticket_documents.zh.yml")
        File.write(zh_path, {
          "zh" => {
            "ticket_documents" => {
              "pdf" => { "production_title" => "ZH_SYNTHETIC_PDF_TITLE" },
              "wallet" => { "valid" => "ZH_SYNTHETIC_VALID" }
            }
          }
        }.to_yaml)
        zh_hant_path = File.join(dir, "ticket_documents.zh-Hant.yml")
        File.write(zh_hant_path, "")

        backend = build_isolated_backend(english_path, zh_path, zh_hant_path)
        expect(backend.translate(:zh, "ticket_documents.pdf.production_title")).to eq("ZH_SYNTHETIC_PDF_TITLE")
        expect(backend.translate(:"zh-Hant", "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
        expect(backend.translate(:"zh-Hant", "ticket_documents.wallet.valid")).to eq("Valid")
      end
    end

    it "falls back to English when ticket_documents target entries have bad, reserved, or missing placeholders" do
      Dir.mktmpdir do |dir|
        english_path = File.join(dir, "ticket_documents.en.yml")
        FileUtils.cp(english_ticket_docs_source, english_path)
        ja_path = File.join(dir, "ticket_documents.ja.yml")
        File.write(ja_path, {
          "ja" => {
            "ticket_documents" => {
              "pdf" => {
                "seller_line" => "SYN %%{seller} / %{service}",
                "production_title" => "SYN_VALID_TITLE"
              },
              "wallet" => {
                "description" => "SYN %{evnt}",
                "valid" => "SYN %{scope}",
                "invalid" => "SYN %{default}",
                "status_change" => "SYN Ticket status without marker",
                "date_change" => "SYN Event time changed to %%@",
                "status" => "SYN_STATUS"
              }
            }
          }
        }.to_yaml)

        backend = build_isolated_backend(english_path, ja_path)

        expect(backend.translate(:ja, "ticket_documents.pdf.production_title")).to eq("SYN_VALID_TITLE")
        expect(backend.translate(:ja, "ticket_documents.pdf.seller_line", seller: "Island Promoters", service: "HåfaPass"))
          .to eq("Sold by Island Promoters · Tickets by HåfaPass")
        expect(backend.translate(:ja, "ticket_documents.wallet.description", event: "Island Music Night"))
          .to eq("Ticket for Island Music Night")
        expect(backend.translate(:ja, "ticket_documents.wallet.valid")).to eq("Valid")
        expect(backend.translate(:ja, "ticket_documents.wallet.invalid")).to eq("Not valid for entry")
        expect(backend.translate(:ja, "ticket_documents.wallet.status_change")).to eq("Ticket status: %@")
        expect(backend.translate(:ja, "ticket_documents.wallet.date_change")).to eq("Event time changed to %@")
        expect(backend.translate(:ja, "ticket_documents.wallet.status")).to eq("SYN_STATUS")
      end
    end

    it "rejects Unicode-only whitespace in compatible_string?, sanitize_tree, and target document catalogs" do
      unicode_blanks = ["\u3000", "\u00A0", " \u3000\u00A0\t\n "]

      unicode_blanks.each do |blank_value|
        expect(I18nTargetFallback.compatible_string?("EVENT TICKET", blank_value)).to be(false)
        expect(I18nTargetFallback.sanitize_tree(blank_value)).to be_nil
        expect(I18nTargetFallback.sanitize_tree(["Valid", blank_value])).to be_nil
      end

      expect(I18nTargetFallback.compatible_string?("EVENT TICKET", "\u3000SYN_TITLE\u00A0")).to be(true)
      expect(I18nTargetFallback.sanitize_tree(" \u3000Keep\u00A0 ")).to eq(" \u3000Keep\u00A0 ")
      expect(I18nTargetFallback.sanitize_tree(["Valid", "\u3000Keep\u00A0"])).to eq(["Valid", "\u3000Keep\u00A0"])

      sanitized_without_en = I18nTargetFallback.sanitize_non_english_roots(
        ja: {
          ideographic: "\u3000",
          nbsp: "\u00A0",
          mixed: " \u3000\u00A0\t\n ",
          blank_array: ["Jan", "\u3000"],
          nbsp_array: ["Jan", "\u00A0"],
          mixed_array: ["Jan", " \u3000\u00A0\t\n "],
          valid_string: "\u3000Keep\u00A0",
          valid_array: ["Jan", "\u3000Feb\u00A0"]
        }
      )
      expect(sanitized_without_en).to eq(
        ja: {
          valid_string: "\u3000Keep\u00A0",
          valid_array: ["Jan", "\u3000Feb\u00A0"]
        }
      )

      Dir.mktmpdir do |dir|
        english_path = File.join(dir, "ticket_documents.en.yml")
        FileUtils.cp(english_ticket_docs_source, english_path)
        ja_path = File.join(dir, "ticket_documents.ja.yml")
        File.write(ja_path, {
          "ja" => {
            "ticket_documents" => {
              "pdf" => {
                "production_title" => "\u3000",
                "rehearsal_title" => "\u00A0"
              },
              "wallet" => {
                "valid" => " \u3000\u00A0\t\n ",
                "status" => "\u3000SYN_STATUS\u00A0"
              }
            }
          }
        }.to_yaml)

        backend = build_isolated_backend(english_path, ja_path)
        expect(backend.translate(:ja, "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
        expect(backend.translate(:ja, "ticket_documents.pdf.rehearsal_title")).to eq("TEST TICKET - REHEARSAL ONLY")
        expect(backend.translate(:ja, "ticket_documents.wallet.valid")).to eq("Valid")
        expect(backend.translate(:ja, "ticket_documents.wallet.status")).to eq("\u3000SYN_STATUS\u00A0")
      end
    end

    it "ignores misfiled en or foreign locale roots inside ticket_documents target files" do
      Dir.mktmpdir do |dir|
        english_path = File.join(dir, "ticket_documents.en.yml")
        FileUtils.cp(english_ticket_docs_source, english_path)
        ja_path = File.join(dir, "ticket_documents.ja.yml")
        File.write(ja_path, {
          "en" => {
            "ticket_documents" => {
              "pdf" => { "production_title" => "HIJACKED_EN_TITLE" },
              "wallet" => { "valid" => "HIJACKED_EN_VALID" }
            }
          },
          "ko" => {
            "ticket_documents" => {
              "wallet" => { "valid" => "FOREIGN_KO_VALID" }
            }
          },
          "ja" => {
            "ticket_documents" => {
              "wallet" => { "valid" => "SYN_JA_VALID" }
            }
          }
        }.to_yaml)

        backend = build_isolated_backend(english_path, ja_path)

        expect(backend.translate(:en, "ticket_documents.pdf.production_title")).to eq("EVENT TICKET")
        expect(backend.translate(:en, "ticket_documents.wallet.valid")).to eq("Valid")
        expect(backend.translate(:ko, "ticket_documents.wallet.valid")).to eq("Valid")
        expect(backend.translate(:ja, "ticket_documents.wallet.valid")).to eq("SYN_JA_VALID")
      end
    end
  end

  describe "end-to-end email, ticket PDF, receipt PDF, and wallet label fallback across all six locales" do
    let(:event) do
      create(:event, :published, title: "Island Music Night", venue_name: "Tumon Bay",
        venue_address: "100 Pale San Vitores Rd", timezone: "Pacific/Guam",
        starts_at: Time.utc(2026, 11, 20, 9, 0), ends_at: Time.utc(2026, 11, 20, 12, 0))
    end
    let(:ticket_type) { create(:ticket_type, event: event, name: "General Admission") }

    before { with_locales_enabled(AppLocale::SUPPORTED, machine_translation: false) }

    it "renders English emails, ticket PDFs, receipt PDFs, and wallet labels cleanly when target files are missing or empty" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        FileUtils.cp(english_email_source, File.join(root, "email_locales/en.yml"))
        FileUtils.cp(email_loader, File.join(root, "locales/emails.rb"))
        FileUtils.cp(english_ticket_docs_source, File.join(root, "locales/ticket_documents.en.yml"))
        File.write(File.join(root, "locales/receipt_dates.yml"), {
          "en" => { "time" => { "formats" => { "receipt" => "%B %-d, %Y %-I:%M %p %Z" } } },
          "ja" => { "time" => { "formats" => { "receipt" => "" } } },
          "zh" => { "time" => { "formats" => { "receipt" => "ZH_SYNTHETIC_%Y" } } }
        }.to_yaml)

        # Mix missing (ko, tl), empty (ja, zh-Hant), malformed (pt), and synthetic zh (to prove zh-Hant never inherits zh).
        File.write(File.join(root, "email_locales/ja.yml"), "")
        File.write(File.join(root, "email_locales/zh-Hant.yml"), "{}\n")
        File.write(File.join(root, "email_locales/pt.yml"), "emails: [invalid\n")
        File.write(File.join(root, "email_locales/zh.yml"), {
          "emails" => { "order_confirmation" => { "heading" => "ZH_SYNTHETIC_CONFIRMED" } }
        }.to_yaml)

        File.write(File.join(root, "locales/ticket_documents.ja.yml"), "")
        File.write(File.join(root, "locales/ticket_documents.zh-Hant.yml"), "# empty\n")
        File.write(File.join(root, "locales/ticket_documents.pt.yml"), "pt: [invalid\n")

        base_en_paths = I18n.load_path.reject { |path| path.to_s.start_with?(Rails.root.join("config/locales").to_s) }
        isolated_paths = base_en_paths + [
          Rails.root.join("config/locales/en.yml").to_s,
          File.join(root, "locales/emails.rb"),
          File.join(root, "locales/ticket_documents.en.yml"),
          File.join(root, "locales/ticket_documents.ja.yml"),
          File.join(root, "locales/ticket_documents.zh-Hant.yml"),
          File.join(root, "locales/ticket_documents.pt.yml"),
          File.join(root, "locales/receipt_dates.yml")
        ]

        with_isolated_i18n_load_path(isolated_paths) do
          target_locales.each do |locale|
            order = create(:order, event: event, locale: locale)
            ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type)

            # Email copy
            payload = EmailService.prepare_delivery_payload(create(:message_delivery, order: order))
            expect(payload.fetch("subject")).to eq("Your HåfaPass Tickets - Island Music Night")
            if locale == "zh"
              expect(payload.fetch("html")).to include("ZH_SYNTHETIC_CONFIRMED")
            else
              expect(payload.fetch("html")).to include("Your tickets are confirmed!")
              expect(payload.fetch("html")).not_to include("ZH_SYNTHETIC_CONFIRMED")
            end

            # Ticket PDF
            pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(ticket).generate)).pages.map(&:text).join("\n")
            expect(pdf_text).to include("TEST TICKET - REHEARSAL ONLY", "For testing only - no real event admission",
              "Sold by #{event.organizer_profile.business_name} · Tickets by HåfaPass")

            # Receipt PDF
            receipt_lines = ReceiptPdfGenerator.new(order).send(:receipt_lines)
            expect(receipt_lines.join("\n")).to include("Order number: #{order.reference}", "Total paid:")
            expect(ReceiptPdfGenerator.new(order).generate).to start_with("%PDF")
            expect(receipt_lines.join("\n")).not_to include("ZH_SYNTHETIC_") unless locale == "zh"

            # Wallet pass state labels
            state = Wallet::PassState.new(ticket)
            expect(state.status_label).to eq("Valid")
            expect(state.label(:description, event: event.title)).to eq("Ticket for Island Music Night")
          end
        end
      end
    end

    it "guards TicketPdfGenerator and ReceiptPdfGenerator against blank or broken in-memory target resources" do
      purchased_at = Time.utc(2026, 10, 15, 4, 30)
      order = create(:order, event: event, locale: "ja", completed_at: purchased_at)
      ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type)

      I18n.backend.eager_load!
      I18n.backend.store_translations(:ja,
        ticket_documents: {
          pdf: {
            rehearsal_title: "",
            date_format: nil,
            seller_line: "Broken %{missing_placeholder}"
          }
        },
        time: { formats: { receipt: "" } })

      pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(ticket).generate)).pages.map(&:text).join("\n")
      expect(pdf_text).to include("TEST TICKET - REHEARSAL ONLY",
        "Sold by #{event.organizer_profile.business_name} · Tickets by HåfaPass")

      ["Only %{seller}", "Only %{service}", "Reserved %{scope} %{seller} %{service}",
        "Escaped %%{seller} %{service}", "Escaped %{seller} %%{service}"].each do |line|
        I18n.backend.store_translations(:ja, ticket_documents: { pdf: { seller_line: line } })
        pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(ticket).generate)).pages.map(&:text).join("\n")
        expect(pdf_text).to include("Sold by #{event.organizer_profile.business_name} · Tickets by HåfaPass")
      end

      I18n.backend.store_translations(:ja, ticket_documents: { pdf: { seller_line: "[TARGET] %{service} / %{seller}" } })
      pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(ticket).generate)).pages.map(&:text).join("\n")
      expect(pdf_text).to include("[TARGET] HåfaPass / #{event.organizer_profile.business_name}")

      receipt_lines = I18n.with_locale(:ja) { ReceiptPdfGenerator.new(order).send(:receipt_lines) }
      expected_order_date = I18n.l(purchased_at.in_time_zone(event.timezone), format: :receipt, locale: :en)
      expect(expected_order_date).to eq("October 15, 2026 2:30 PM ChST")
      expect(receipt_lines).to include(I18n.t("emails.receipt.order_date", date: expected_order_date, locale: :ja))
    ensure
      I18n.reload!
    end

    it "falls back to English end-to-end for escaped seller placeholders, bad wallet placeholders, and misfiled en roots" do
      Dir.mktmpdir do |root|
        FileUtils.mkdir_p(File.join(root, "email_locales"))
        FileUtils.mkdir_p(File.join(root, "locales"))
        FileUtils.cp(english_email_source, File.join(root, "email_locales/en.yml"))
        FileUtils.cp(email_loader, File.join(root, "locales/emails.rb"))
        FileUtils.cp(english_ticket_docs_source, File.join(root, "locales/ticket_documents.en.yml"))
        File.write(File.join(root, "locales/receipt_dates.yml"), {
          "en" => { "time" => { "formats" => { "receipt" => "%B %-d, %Y %-I:%M %p %Z" } } }
        }.to_yaml)

        File.write(File.join(root, "email_locales/ja.yml"), {
          "emails" => {
            "order_confirmation" => {
              "heading" => "SYN %{scope}",
              "seller_disclosure" => "SYN %%{seller} / %{service} / %{operator}"
            },
            "receipt" => {
              "seller_line" => "SYN %%{seller} / %{service}"
            }
          }
        }.to_yaml)

        File.write(File.join(root, "locales/ticket_documents.ja.yml"), {
          "en" => {
            "ticket_documents" => {
              "wallet" => { "valid" => "HIJACKED_EN_VALID" }
            }
          },
          "ja" => {
            "ticket_documents" => {
              "pdf" => {
                "seller_line" => "SYN %%{seller} / %{service}"
              },
              "wallet" => {
                "description" => "SYN %{evnt}",
                "valid" => "SYN %{scope}",
                "status_change" => "SYN Ticket status without marker",
                "date_change" => "SYN Event time changed to %%@"
              }
            }
          }
        }.to_yaml)

        base_en_paths = I18n.load_path.reject { |path| path.to_s.start_with?(Rails.root.join("config/locales").to_s) }
        isolated_paths = base_en_paths + [
          Rails.root.join("config/locales/en.yml").to_s,
          File.join(root, "locales/emails.rb"),
          File.join(root, "locales/ticket_documents.en.yml"),
          File.join(root, "locales/ticket_documents.ja.yml"),
          File.join(root, "locales/receipt_dates.yml")
        ]

        with_isolated_i18n_load_path(isolated_paths) do
          order = create(:order, event: event, locale: "ja")
          ticket = create(:ticket, order: order, event: event, ticket_type: ticket_type)
          seller_name = event.organizer_profile.business_name

          payload = EmailService.prepare_delivery_payload(create(:message_delivery, order: order))
          expect(payload.fetch("html")).to include("Your tickets are confirmed!")
          expect(payload.fetch("html")).to include("Event seller: #{seller_name}.")
          expect(payload.fetch("html")).not_to include("%{seller}")

          receipt_text = ReceiptPdfGenerator.new(order).send(:receipt_lines).join("\n")
          expect(receipt_text).to include("Sold by #{seller_name} · Tickets by HåfaPass")
          expect(receipt_text).to include("Event seller: #{seller_name}.")
          expect(receipt_text).not_to include("%{seller}")

          pdf_text = PDF::Reader.new(StringIO.new(TicketPdfGenerator.new(ticket).generate)).pages.map(&:text).join("\n")
          expect(pdf_text).to include("Sold by #{seller_name} · Tickets by HåfaPass")
          expect(pdf_text).not_to include("%{seller}")

          state = Wallet::PassState.new(ticket)
          expect(state.label(:description, event: event.title)).to eq("Ticket for Island Music Night")
          expect(state.label(:valid)).to eq("Valid")
          expect(state.status_label).to eq("Valid")
          expect(state.label(:status_change)).to eq("Ticket status: %@")
          expect(state.label(:date_change)).to eq("Event time changed to %@")
          expect(I18n.t("ticket_documents.wallet.valid", locale: :en)).to eq("Valid")
        end
      end
    end
  end
end
