package com.brightforge.exa.messaging

/**
 * The name of a chat, recovered from its notification title.
 *
 * A busy group's title is not its name: WhatsApp posts "Group (35
 * messages): Sender" and Teams "Group: Sender", and both change with every
 * message. Used raw as the conversation key, each new message made a new
 * chat and every re-post of the shade's recent messages was stored again as
 * new, so the digest filed work it had already handled.
 *
 * Mirrors `lib/data/models/chat_title.dart` exactly: replies are cached
 * here under this key and requested from Dart under that one.
 */
object ChatTitle {
    private val COUNT = Regex("""\s*\(\d+\s+(?:new\s+)?messages?\)""", RegexOption.IGNORE_CASE)

    fun clean(title: String, isGroup: Boolean, senders: Collection<String?>): String {
        val original = title.trim()
        var name = original
        val count = COUNT.find(name)
        if (count != null) {
            val rest = name.substring(count.range.last + 1)
            name = (name.substring(0, count.range.first) +
                (if (rest.trimStart().startsWith(":")) "" else rest)).trim()
        }
        if (isGroup) {
            val colon = name.lastIndexOf(": ")
            if (colon > 0) {
                val suffix = name.substring(colon + 2).trim().lowercase()
                val known = senders
                    .mapNotNull { it?.trim()?.takeIf { s -> s.isNotEmpty() }?.lowercase() }
                    .toSet()
                if (suffix.isNotEmpty() && suffix in known) {
                    name = name.substring(0, colon).trim()
                }
            }
        }
        return name.ifEmpty { original }
    }
}
