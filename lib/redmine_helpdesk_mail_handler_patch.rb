module RedmineHelpdeskMailHandlerPatch
  private
  def target_project
    sender_project || super
  end

  # Overrides the dispatch_to_default method to
  # set the owner-email of a new issue created by
  # an email request
  def dispatch_to_default
    issue = receive_issue
    roles = if issue.author.class == AnonymousUser
      Role.where(builtin: issue.author.id)
    else
      issue.author.roles_for_project(issue.project)
    end
    first_reply_enabled = send_first_reply_enabled?(issue.project)
    first_reply_sent = false
    skipped_note_saved = false

    # Keep the legacy TI sender auto-assignment behavior without
    # overriding project defaults for regular single-project senders.
    sender_email = @email.from.first.to_s
    if sender_email.include?("@targetintegration.com")
      issue.update_columns({assigned_to_id: User.current.id})
    end

    # add owner-email only if the author has assigned some role with
    # permission treat_user_as_supportclient enabled
    if issue.author.type.eql?("AnonymousUser") || roles.any? {|role| role.allowed_to?(:treat_user_as_supportclient) }
      sender_email = @email.from.first

      # any cc handling needed?
      custom_value = custom_field_value(issue.project,'cc-handling')
      if (!@email.cc.nil?) && custom_value.present? && (custom_value.value == '1')
        carbon_copy = @email[:cc].formatted.join(', ')
        custom_value = custom_field_value(issue,'copy-to')
        custom_value.value = carbon_copy
        custom_value.save(:validate => false)
      else
        carbon_copy = nil
      end

      issue.reload
      issue.description = email_details + issue.description
      issue.save
      skipped_note_saved = true

      custom_value = custom_field_value(issue,'owner-email')
      if custom_value.present? && custom_value.value.to_s.strip.empty?
        custom_value.value = sender_email
        custom_value.save(:validate => false) # skip validation!
      else
        # Email owner field was already set by some preprocess hooks.
        # So now we need to send message to another recepient.
        sender_email = custom_value.value.to_s.strip if custom_value.present?
      end

      # regular email sending to known users is done
      # on the first issue.save. So we need to send
      # the notification email to the supportclient
      # on our own.
      if sender_email.present?
        mail_params = {
          :recipient => sender_email,
          :carbon_copy => carbon_copy
        }
        mail_params[:first_reply] = true if first_reply_enabled
        HelpdeskMailer.email_to_supportclient(issue, mail_params).deliver
        first_reply_sent = true if first_reply_enabled
      end
    end

    if first_reply_enabled && !first_reply_sent && sender_email.present?
      HelpdeskMailer.email_to_supportclient(
        issue, {
          :recipient => sender_email,
          :first_reply => true
        }
      ).deliver
    end

    # tell the team about client files that could not be saved
    note = helpdesk_skipped_attachments_note
    if note.present? && !skipped_note_saved
      issue.reload
      issue.description = note + issue.description.to_s
      issue.save
    end

    after_dispatch_to_default_hook issue
    return issue
  end

  # let other plugins the chance to override this
  # method to hook into dispatch_to_default
  def after_dispatch_to_default_hook(issue)
  end

  # Saves every file of the email on +obj+ (issue or journal's issue).
  #
  # Each file is handled on its own: a file Redmine refuses (too large,
  # forbidden extension, unreadable encoding, ...) no longer aborts the
  # others or the whole email. Refused files are logged and listed in the
  # ticket (see helpdesk_skipped_attachments_note), so the team knows a
  # client document is missing instead of it silently disappearing.
  def add_attachments(obj)
    return if email.attachments.nil? || email.attachments.empty?

    email.attachments.each_with_index do |attachment, i|
      filename = attachment.filename.to_s.strip
      filename = "attachment-#{i + 1}" if filename.empty?
      begin
        # body.decoded keeps the file bytes as sent; #decoded transcodes
        # text/* files and can raise on unknown charsets
        content = attachment.body.decoded
        next if content.nil? || content.bytesize == 0

        a = Attachment.create(:container => obj,
                              :file => content,
                              :filename => filename,
                              :author => user,
                              :content_type => attachment.mime_type)
        if a.persisted?
          obj.attachments << a
        else
          helpdesk_skip_attachment(filename, a.errors.full_messages.join(', '))
        end
      rescue => e
        helpdesk_skip_attachment(filename, "#{e.class}: #{e.message}")
      end
    end
  end

  def helpdesk_skip_attachment(filename, reason)
    logger&.error "MailHandler: attachment #{filename} of message #{email.message_id} could not be saved: #{reason}"
    (@helpdesk_skipped_attachments ||= []) << [filename, reason]
  end

  # Text listing the email's files that could not be saved, or ''.
  def helpdesk_skipped_attachments_note
    return '' if @helpdesk_skipped_attachments.blank?
    lines = @helpdesk_skipped_attachments.map { |name, reason| "* #{name} (#{reason})" }
    "Attachments of this email that could not be added to the ticket:\n" +
      lines.join("\n") + "\n\n"
  end

  # Overrides the receive_issue_reply method
  def receive_issue_reply(issue_id, from_journal=nil)
    issue = Issue.find_by_id(issue_id)
    return unless issue

    # reopening a closed issues by email
    custom_value = custom_field_value(issue.project,'reopen-issues-with')
    if issue.closed?
      reopen_status_id = ''
      if custom_value.present? && custom_value.value.present?
        reopen_status_id = IssueStatus.where("name = ?", custom_value.value).try(:first).try(:id)
      end
      if reopen_status_id.blank?
        reopen_status_id = IssueStatus.find_by_id(2).try(:id)
        reopen_status_id = IssueStatus.where("name = ?", "In Progress").try(:first).try(:id) if reopen_status_id.blank?
      end
      if reopen_status_id.present?
        issue.update(status_id: reopen_status_id)
        # issue.assigned_to = nil
        # issue.save
      end
    else
      if issue.assigned_to_id.present? && issue.status.try(:name).to_s == "Waiting for Customer"
        user_members = issue.project.memberships.where(user_id: user.id)
        if user_members.present?
          user_roles = user_members.map(&:roles).flatten.map(&:name).compact.uniq
          if user_roles.include?("Customer")
            assig_members = issue.project.memberships.where(user_id: issue.assigned_to.id)
            if assig_members.present?
              assig_roles = assig_members.map(&:roles).flatten.map(&:name).compact.uniq
              if assig_roles.include?("Customer")
                memberships = issue.project.memberships.shuffle
                ms = memberships.detect do |mem|
                  mem.roles.map(&:name).include?("Second Lead Consultant")
                end
                if ms.present?
                  issue.update(assigned_to_id: ms.user_id)
                end
              end
            end
          end
        end
      end
    end

    # call original method
    super

    # store email-details before each note
    last_journal = Journal.find(issue.last_journal_id)
    last_journal.notes = email_details + last_journal.notes
    last_journal.save

    return last_journal
  end

  def custom_field_value(issue,name)
    custom_field = CustomField.find_by_name(name)
    CustomValue.where(
      "customized_id = ? AND custom_field_id = ?", issue.try(:id), custom_field.try(:id)
    ).first
  end

  # Senders who belong to exactly one active project are routed to it;
  # everyone else follows the normal Redmine flow.
  def sender_project
    return unless user.is_a?(User) && !user.anonymous?

    projects = user.memberships.active
      .joins(:project)
      .merge(Project.active)
      .includes(:project)
      .map(&:project)
      .uniq

    projects.one? ? projects.first : nil
  end

  def send_first_reply_enabled?(project)
    custom_field = CustomField.find_by_name('helpdesk-send-first-reply')
    value = project&.custom_value_for(custom_field).try(:value)
    return true if value.nil?

    ActiveModel::Type::Boolean.new.cast(value)
  end

  def email_details
    details =  "From: " + @email[:from].formatted.first + "\n"
    details << "To:   " + @email[:to].formatted.join(', ') + "\n" if !@email.to.nil?
    details << "Cc:   " + @email[:cc].formatted.join(', ') + "\n" if !@email.cc.nil?
    details << "Date: " + @email[:date].to_s + "\n"
    "<pre>\n" + Mail::Encodings.unquote_and_convert_to(details, 'utf-8') + "</pre>\n\n" +
      helpdesk_skipped_attachments_note
  end

end # module RedmineHelpdeskMailHandlerPatch

# Add module to MailHandler class
MailHandler.prepend(RedmineHelpdeskMailHandlerPatch)
