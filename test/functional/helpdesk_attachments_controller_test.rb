require File.dirname(__FILE__) + '/../test_helper'
require 'tmpdir'

# Signed attachment links work without a login; screenshots open in place
# (so mail clients can show them), other files download.
class HelpdeskAttachmentsControllerTest < ActionController::TestCase
  fixtures :all

  PNG = ['89504e470d0a1a0a0000000d4948445200000001000000010806000000' \
         '1f15c4890000000d49444154789c6360000002000154a24f5d0000000049454e44ae426082'].pack('H*')

  def setup
    User.current = nil
    @request.session[:user_id] = nil
    with_settings_login_required
    @storage_path = Attachment.storage_path
    Attachment.storage_path = Dir.mktmpdir
    @issue = Issue.find(1)
  end

  def teardown
    FileUtils.rm_rf(Attachment.storage_path)
    Attachment.storage_path = @storage_path
    Setting.clear_cache
  end

  def test_image_is_served_inline_without_login
    a = create_attachment('screenshot.png', PNG, 'image/png')
    get :download, :params => link_params(a)
    assert_response :success
    assert_equal 'image/png', response.media_type
    assert_match(/\Ainline/, response.headers['Content-Disposition'])
  end

  def test_other_file_is_downloaded
    a = create_attachment('report.txt', 'r', 'text/plain')
    get :download, :params => link_params(a)
    assert_response :success
    assert_match(/\Aattachment/, response.headers['Content-Disposition'])
  end

  def test_wrong_token_is_refused
    a = create_attachment('screenshot.png', PNG, 'image/png')
    get :download, :params => link_params(a).merge(:token => 'x' * 64)
    assert_response 404
  end

  private

  def with_settings_login_required
    Setting.login_required = '1'
  end

  def link_params(a)
    { :id => a.id, :token => HelpdeskAttachmentLink.token_for(a), :filename => a.filename }
  end

  def create_attachment(name, content, type)
    path = File.join(Dir.mktmpdir, name)
    File.binwrite(path, content)
    Attachment.create!(:container => @issue, :author => User.find(1),
                       :file => Rack::Test::UploadedFile.new(path, type, true))
  end
end
