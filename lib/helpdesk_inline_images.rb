require 'cgi'
require 'uri'
require 'securerandom'

#
# Keeps screenshots visible in the body of outgoing emails.
#
# Screenshots in notes point at Redmine attachment URLs
# (/attachments/download/12/image.png) or, in helpdesk mails, at bare file
# names (image.png). Mail clients can't load either: one needs a Redmine
# login, the other isn't a URL at all. This module swaps those images for
# inline (cid:) parts carried inside the email itself. Images that can't be
# embedded (too big, plain-text mail, ...) get a signed link instead
# (/helpdesk/attachments/:id/:token/:filename), which opens without a login.
#
# Registered as a mail interceptor, so it covers every Redmine email (issue
# notifications, helpdesk replies, ...) whatever the delivery method. Only
# attachments of the mail's own issue/project (X-Redmine-* headers) are
# embedded, so a note can't pull in files from elsewhere.
#
module HelpdeskInlineImages
  MAX_IMAGE_BYTES = 10 * 1024 * 1024
  MAX_TOTAL_BYTES = 20 * 1024 * 1024
  # Widest a screenshot is shown in an email (px); wider ones are scaled
  # down so a full-screen capture doesn't stretch the email.
  MAX_DISPLAY_WIDTH = 600

  # <img ... src="..."> / src='...'
  IMG_SRC_RE = /(<img\b[^>]*?(?<![\w-])src\s*=\s*)(["'])(.*?)\2/im
  # width= / height= attributes of a tag
  SIZE_ATTR_RE = /\s(?:width|height)\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)/i
  STYLE_ATTR_RE = /(\sstyle\s*=\s*)(["'])(.*?)\2/im
  # /attachments/12, /attachments/download/12/x.png, /attachments/thumbnail/12/200
  ATTACHMENT_PATH_RE = %r{/attachments/(?:download/|thumbnail/)?(\d+)(?:/|\z)}
  # signed links made by this module (never resolved again)
  SIGNED_PATH_RE = %r{/helpdesk/attachments/\d+/}
  # images in the text part: !image.png!, !>{width:50%}image.png(title)!,
  # ![alt](image.png "title") and bare URLs
  TEXTILE_IMG_RE = /!(?:[<>=]|\{[^}\n]*\}|\([^)\n]*\))*([^\s!(){}]+?)(?:\([^)\n]*\))?!/
  MARKDOWN_IMG_RE = /!\[[^\]\n]*\]\(\s*<?([^)\s>]+)>?(?:\s+["'][^"'\n]*["'])?\s*\)/
  URL_RE = %r{https?://[^\s<>"'\])]+}i

  # Mail interceptor hook
  def self.delivering_email(message)
    embed_in_message(message)
  rescue => e
    Rails.logger.error "Helpdesk: could not embed inline images: #{e.class}: #{e.message}"
  end

  # Makes the screenshots of +message+ visible without a Redmine login:
  # inline in the html part, signed links in the text part.
  def self.embed_in_message(message)
    issue, project = context_for(message)
    return if issue.nil? && project.nil?

    sign_text_part(message, issue, project)
    embed_html_part(message, issue, project)
  end

  # Rewrites the html part of +message+ so attachment screenshots are inline
  # (or, when they can't be embedded, load from a signed link).
  def self.embed_html_part(message, issue, project)
    return unless message.multipart?
    html_part = message.html_part
    return if html_part.nil?

    cids = {}
    original = html_part.decoded.to_s
    html = rewrite_images(original, issue: issue, project: project) do |attachment|
      cids[attachment.id] ||= "#{SecureRandom.hex(12)}@#{cid_domain}"
    end
    return if html == original

    if cids.empty?
      new_html = Mail::Part.new
      new_html.content_type = 'text/html; charset=UTF-8'
      new_html.body = html
      replace_part(message, html_part, new_html)
      message.instance_variable_set(:@html_part, nil) if message.instance_variable_defined?(:@html_part)
      return
    end

    related = Mail::Part.new
    related.content_type = 'multipart/related'
    new_html = Mail::Part.new
    new_html.content_type = 'text/html; charset=UTF-8'
    new_html.body = html
    related.add_part(new_html)
    Attachment.where(id: cids.keys).each do |a|
      related.attachments.inline[a.filename] = {
        :content => File.binread(a.diskfile),
        :content_id => "<#{cids[a.id]}>"
      }
    end
    replace_part(message, html_part, related)
    # Mail caches the html part when it was built with html_part { }; drop
    # it so html_part finds the new one
    message.instance_variable_set(:@html_part, nil) if message.instance_variable_defined?(:@html_part)
  end

  # Replaces the src of every <img> in +html+ that resolves to an image
  # attachment of the issue/project: with the cid the block returns for it
  # when it can be embedded, otherwise with its signed (login-free) link.
  # Without a block every image gets the signed link. Stops embedding once
  # MAX_TOTAL_BYTES is reached (later images get the signed link).
  # With +size+, rewritten images are also capped at MAX_DISPLAY_WIDTH.
  def self.rewrite_images(html, issue: nil, project: nil, size: true)
    seen = {}
    total = 0
    html.gsub(IMG_SRC_RE) do
      m = Regexp.last_match
      a = attachment_for(CGI.unescapeHTML(m[3]), issue: issue, project: project)
      src =
        if a.nil?
          nil
        elsif block_given? && embeddable?(a) &&
              (seen[a.id] || total + a.filesize.to_i <= MAX_TOTAL_BYTES)
          unless seen[a.id]
            seen[a.id] = true
            total += a.filesize.to_i
          end
          "cid:#{yield(a).to_s.sub(/\Acid:/, '')}"
        elsif (url = signed_url(a))
          CGI.escapeHTML(url)
        end
      # marker so the whole tag can be sized below
      src ? "#{m[1]}#{m[2]}#{src}#{m[2]}\u0000#{a.id}\u0000" : m[0]
    end.gsub(/(<img\b[^>]*?)\u0000(\d+)\u0000([^>]*>)/im) do
      tag = "#{$1}#{$3}"
      size ? size_tag(tag, Attachment.find_by(id: $2.to_i)) : tag
    end.gsub(/\u0000\d+\u0000/, '')
  end

  # Caps an <img> tag at MAX_DISPLAY_WIDTH: sets width= (for Outlook) and
  # max-width/height:auto (for the others). A smaller width set in the
  # editor is kept; height= is dropped so the picture keeps its proportions.
  def self.size_tag(tag, attachment)
    set = tag[/\swidth\s*=\s*["']?(\d+)(?:px)?["']?(?=[\s>\/])/i, 1]&.to_i
    set ||= tag.match(STYLE_ATTR_RE)&.[](3).to_s[/(?<![\w-])width\s*:\s*(\d+)px/i, 1]&.to_i
    natural = attachment && image_width(attachment)
    width = [set, natural, MAX_DISPLAY_WIDTH].compact.reject(&:zero?).min
    width = nil if set.nil? && natural.nil? # unknown: let max-width do it
    style = "max-width:#{width ? '100%' : "#{MAX_DISPLAY_WIDTH}px"};height:auto;"

    tag = tag.gsub(SIZE_ATTR_RE, '')
    if (sm = tag.match(STYLE_ATTR_RE))
      kept = sm[3].split(';').reject { |d| d =~ /\A\s*(?:max-)?(?:width|height)\s*:/i }.map(&:strip).reject(&:empty?)
      tag = tag.sub(STYLE_ATTR_RE) { "#{sm[1]}#{sm[2]}#{style}#{kept.join(';')}#{sm[2]}" }
    else
      tag = tag.sub(/\s*\/?>\z/) { |close| %( style="#{style}"#{close}) }
    end
    width ? tag.sub(/\A<img\b/i, %(<img width="#{width}")) : tag
  end

  # Pixel width of an image attachment read from its file header (PNG, GIF,
  # JPEG, BMP, WebP), or nil when it can't be read.
  def self.image_width(attachment)
    data = File.binread(attachment.diskfile, 256 * 1024)
    return nil if data.nil? || data.bytesize < 30
    if data.start_with?("\x89PNG".b)
      data[16, 4].unpack1('N')
    elsif data.start_with?('GIF8')
      data[6, 2].unpack1('v')
    elsif data.start_with?('BM')
      data[18, 4].unpack1('l<').abs
    elsif data[0, 4] == 'RIFF' && data[8, 4] == 'WEBP'
      case data[12, 4]
      when 'VP8X' then (data[24, 3] + "\0").unpack1('V') + 1
      when 'VP8 ' then data[26, 2].unpack1('v') & 0x3fff
      when 'VP8L' then (data[21, 4].unpack1('V') & 0x3fff) + 1
      end
    elsif data.start_with?("\xFF\xD8".b)
      jpeg_width(data)
    end
  rescue StandardError
    nil
  end

  def self.jpeg_width(data)
    pos = 2
    while pos + 9 < data.bytesize
      return nil unless data.getbyte(pos) == 0xFF
      marker = data.getbyte(pos + 1)
      if marker == 0xFF
        pos += 1
        next
      end
      if (0xC0..0xCF).cover?(marker) && ![0xC4, 0xC8, 0xCC].include?(marker)
        return data[pos + 7, 2].unpack1('n')
      end
      pos += 2 + data[pos + 2, 2].unpack1('n')
    end
    nil
  end

  # Replaces screenshots in plain +text+ (textile/markdown image markup,
  # attachment URLs and raw <img> tags) with their signed, login-free links.
  def self.sign_text(text, issue: nil, project: nil)
    text = rewrite_images(text.to_s, issue: issue, project: project, size: false)
    resolve = lambda do |match, src|
      a = attachment_for(src, issue: issue, project: project)
      (a && signed_url(a)) || match
    end
    text = text.gsub(MARKDOWN_IMG_RE) { resolve.call($&, $1) }
    text = text.gsub(TEXTILE_IMG_RE) { resolve.call($&, $1) }
    text.gsub(URL_RE) do
      url = $&
      trail = url[/[.,;:!?]+\z/].to_s
      url = url[0, url.length - trail.length]
      resolve.call(url, url) + trail
    end
  end

  # Signed link that downloads +attachment+ without a Redmine login (see
  # HelpdeskAttachmentsController), or nil when there is none.
  def self.signed_url(attachment)
    return nil unless attachment.container.is_a?(Issue)
    host = Setting.host_name.to_s.strip.sub(%r{\A[a-z]+://}i, '').chomp('/')
    return nil if host.empty?
    protocol = Setting.protocol.to_s.presence || 'http'
    "#{protocol}://#{host}/helpdesk/attachments/#{attachment.id}/" \
      "#{HelpdeskAttachmentLink.token_for(attachment)}/#{ERB::Util.url_encode(attachment.filename)}"
  end

  # Swaps the screenshots in the text part of +message+ (or its body, for
  # plain-text mail) for signed links.
  def self.sign_text_part(message, issue, project)
    if message.multipart?
      part = message.text_part
      return if part.nil?
      original = part.decoded.to_s
      text = sign_text(original, issue: issue, project: project)
      return if text == original
      new_text = Mail::Part.new
      new_text.content_type = 'text/plain; charset=UTF-8'
      new_text.body = text
      replace_part(message, part, new_text)
      message.instance_variable_set(:@text_part, nil) if message.instance_variable_defined?(:@text_part)
    elsif message.mime_type.nil? || message.mime_type == 'text/plain'
      original = message.decoded.to_s
      text = sign_text(original, issue: issue, project: project)
      return if text == original
      message.body = text
      message.charset = 'UTF-8'
    end
  end

  # Returns the image attachment an image +src+ points to, or nil when it
  # isn't an image of +issue+'s project (or +project+).
  def self.attachment_for(src, issue: nil, project: nil)
    src = src.to_s.strip
    return nil if src.empty? || src =~ /\A(cid|data):/i

    a = nil
    if (id = attachment_id_from_url(src))
      a = Attachment.find_by(id: id)
      a = nil unless a && allowed?(a, issue, project)
    elsif issue && src !~ %r{[/:]}
      # bare file name, as rendered from !image.png! without attachment context
      name = unescape(src).downcase
      a = issue.attachments.select { |x| x.filename.to_s.downcase == name }.max_by(&:id)
    end
    a if a && a.image?
  end

  def self.attachment_id_from_url(src)
    uri = URI.parse(src)
    return nil if uri.path.to_s =~ SIGNED_PATH_RE
    return nil if uri.host && !own_host?(uri)
    return nil if uri.host.nil? && uri.scheme
    m = uri.path.to_s.match(ATTACHMENT_PATH_RE)
    m && m[1].to_i
  rescue URI::InvalidURIError
    nil
  end

  def self.own_host?(uri)
    expected = Setting.host_name.to_s.strip.downcase.sub(%r{\A[a-z]+://}, '').sub(%r{/.*\z}, '')
    return false if expected.empty?
    actual = uri.host.to_s.downcase
    actual = "#{actual}:#{uri.port}" if uri.port && uri.port != uri.default_port
    actual == expected || (expected !~ /:\d+\z/ && uri.host.to_s.downcase == expected)
  end

  def self.allowed?(attachment, issue, project)
    project ||= issue.project if issue
    return false if project.nil?
    attachment.project.present? && attachment.project.id == project.id
  end

  def self.embeddable?(attachment)
    attachment.image? &&
      attachment.filesize.to_i <= MAX_IMAGE_BYTES &&
      File.readable?(attachment.diskfile)
  end

  def self.context_for(message)
    issue_id = message.header['X-Redmine-Issue-Id'].to_s
    issue = Issue.find_by(id: issue_id.to_i) if issue_id =~ /\A\d+\z/
    project = issue.project if issue
    if project.nil?
      identifier = message.header['X-Redmine-Project'].to_s
      project = Project.find_by(identifier: identifier) if identifier.present?
    end
    [issue, project]
  end

  def self.replace_part(container, old_part, new_part)
    container.parts.each_with_index do |part, i|
      if part.equal?(old_part)
        container.parts[i] = new_part
        return true
      end
      return true if part.multipart? && replace_part(part, old_part, new_part)
    end
    false
  end

  def self.cid_domain
    host = Setting.host_name.to_s.sub(%r{\A[a-z]+://}i, '').sub(%r{[:/].*\z}, '')
    host.present? ? host : 'redmine.local'
  end

  def self.unescape(s)
    s.b.gsub(/%([0-9a-f]{2})/i) { $1.hex.chr }.force_encoding('UTF-8')
  end
end
