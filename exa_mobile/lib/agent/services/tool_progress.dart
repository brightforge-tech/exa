/// What Exa says it is doing while a tool runs: "Checking your schedule."
///
/// Fixed sentences only. They are spoken aloud, over the lock screen too,
/// so they never carry a name, a title or anything a tool read. They say
/// what is being tried, never that it worked: the checked reply does that.
class ToolProgress {
  const ToolProgress._();

  static const _mail = 'Checking your email.';
  static const _chats = 'Looking through your messages.';
  static const _browser = 'Reading that page.';
  static const _phoneApp = 'Working in the app.';
  static const _automation = 'Updating your automations.';
  static const _rules = 'Updating your preferences.';
  static const _systems = 'Checking your connected systems.';
  static const _records = 'Looking through your records.';

  static const lines = <String, String>{
    'search': 'Searching your things.',
    'open_screen': 'Opening that for you.',
    // Tasks and reminders.
    'list_tasks': 'Checking your tasks.',
    'create_task': 'Adding that task.',
    'update_task': 'Updating that task.',
    'complete_task': 'Marking that task done.',
    'delete_task': 'Removing that task.',
    'list_reminders': 'Checking your reminders.',
    'create_reminder': 'Setting that reminder.',
    'update_reminder': 'Changing that reminder.',
    'cancel_reminder': 'Cancelling that reminder.',
    // Schedule and day plan.
    'list_schedule': 'Checking your schedule.',
    'create_schedule_event': 'Adding that to your schedule.',
    'update_schedule_event': 'Changing that event.',
    'delete_schedule_event': 'Removing that event.',
    'sync_device_calendar': 'Checking your phone calendar.',
    'add_to_phone_calendar': 'Preparing that for your phone calendar.',
    'list_day_plan': 'Looking at your day plan.',
    'plan_day_item': 'Updating your day plan.',
    'move_day_plan_item': 'Updating your day plan.',
    'unplan_day_item': 'Updating your day plan.',
    // Email.
    'sync_emails': _mail,
    'read_email_context': _mail,
    'list_mail_accounts': _mail,
    'mark_email_digested': 'Sorting your email.',
    'send_email': 'Sending that email.',
    'delete_email': 'Deleting that email.',
    // Messages and phone.
    'sync_messages': _chats,
    'list_chats': _chats,
    'read_chat': _chats,
    'read_message_context': _chats,
    'mark_message_digested': 'Sorting your messages.',
    'reply_to_chat': 'Sending that reply.',
    'send_sms': 'Working on that text message.',
    'send_whatsapp': 'Working on that WhatsApp message.',
    'find_contact': 'Looking up that contact.',
    'place_call': 'Starting that call.',
    // Files.
    'list_files': 'Looking through your files.',
    'read_file': 'Reading that file.',
    'store_file': 'Saving that file.',
    'write_file': 'Writing that file.',
    'delete_file': 'Deleting that file.',
    'share_file': 'Sharing that file.',
    // Web and browser.
    'web_search': 'Searching the web.',
    'read_web_page': _browser,
    'read_current_browser_page': _browser,
    'read_browser_context': _browser,
    'summarize_browser_page': _browser,
    'list_browser_tabs': 'Checking your browser tabs.',
    // Other apps on the phone.
    'read_screen': 'Looking at the screen.',
    'screen_screenshot': 'Looking at the screen.',
    'open_app': 'Opening the app.',
    'tap_screen': _phoneApp,
    'type_text': _phoneApp,
    'swipe_screen': _phoneApp,
    'press_button': _phoneApp,
    // Scheduled jobs and workflows.
    'list_scheduled_jobs': 'Checking your automations.',
    'create_scheduled_job': 'Setting up that automation.',
    'pause_scheduled_job': _automation,
    'resume_scheduled_job': _automation,
    'mute_scheduled_job': _automation,
    'delete_scheduled_job': _automation,
    'run_scheduled_job_now': 'Running that automation.',
    'list_workflows': 'Checking your workflows.',
    'create_workflow': 'Saving that workflow.',
    'delete_workflow': 'Removing that workflow.',
    // Screens and records.
    'create_dynamic_screen': 'Building that screen.',
    'save_screen': 'Saving that screen.',
    'delete_dynamic_screen': 'Removing that screen.',
    'define_collection': 'Setting up a place for that.',
    'list_collections': _records,
    'list_records': _records,
    'add_record': 'Adding that record.',
    'update_record': 'Updating that record.',
    'delete_record': 'Removing that record.',
    // Rules and saved questions.
    'list_agent_behaviors': 'Checking your preferences.',
    'evaluate_behavior': 'Checking your preferences.',
    'propose_behavior_change': _rules,
    'update_behavior': _rules,
    'activate_behavior': _rules,
    'pause_behavior': _rules,
    'rollback_behavior_version': _rules,
    'flag_for_follow_up': 'Making a note of that.',
    'resolve_follow_up': 'Making a note of that.',
    // Connected systems.
    'list_api_operations': _systems,
    'query_api': _systems,
    'send_api_request': 'Updating your connected system.',
    'delete_api_record': 'Deleting that from your connected system.',
    'list_api_watches': 'Checking what I am watching.',
    'create_api_watch': 'Setting up that watch.',
    'delete_api_watch': 'Removing that watch.',
    // Generated media.
    'generate_image': 'Creating that image.',
    'generate_video': 'Creating that video.',
  };

  static const _lookups = {
    'check',
    'find',
    'get',
    'list',
    'query',
    'read',
    'search',
    'summarize',
    'sync',
  };

  /// The sentence for [toolName]. One the table does not know gets a general
  /// one, never its identifier.
  static String lineFor(String toolName) {
    final known = lines[toolName];
    if (known != null) return known;
    return _lookups.contains(toolName.split('_').first)
        ? 'Looking that up.'
        : 'Working on that.';
  }

  /// Shown but not spoken, and nothing is spoken after it: Exa must not
  /// talk over the call it has just started.
  static bool isSilent(String toolName) => toolName == 'place_call';
}
