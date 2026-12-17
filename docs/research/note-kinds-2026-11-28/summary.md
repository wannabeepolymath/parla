# Note kinds: public UI evidence

Fetched 28 November 2026. Covers all 17 priority products plus Heidi, with 23 original public images. Every product is **partially verified**: a covered product does not mean its complete template catalog or every interaction was established. The JSON records evidence per answer and distinguishes built-ins, community templates, illustrative outputs, and custom-template examples. The earlier six proposed templates were read as background, never used as competitor evidence.

## Choosing the kind

Three patterns recur:

1. **Choose a format on the finished note.** Granola, Jamie, Otter, Fireflies and Notta expose a nearby template control. Small dropdowns often lead to a larger browser with previews. Granola also accepts `/` during capture. [Granola](https://docs.granola.ai/help-center/taking-notes/customise-notes-with-templates), [Notta](https://support.notta.ai/hc/en-us/articles/15451756393243-Generate-AI-Notes-with-templates)
2. **Let a default or rule choose.** Pocket offers Auto Detect; Jamie matches only templates marked for auto-apply; Otter supports meeting-title, participant and classification conditions. Notion has default instructions; Plaud web v4 uses Intelligent generation. These represent different mechanisms, not one interchangeable “auto” setting. [Pocket](https://docs.heypocketai.com/docs/getting-started/day-1), [Jamie](https://docs.meetjamie.ai/getting-started/templates), [Otter](https://help.otter.ai/hc/en-us/articles/31402572907415-Custom-Meeting-Type-Templates)
3. **Rewrite the memo into another output.** Letterly and AudioPen emphasize style, length and output format; Voicenotes offers creations such as tasks and email. These controls need not imply fixed section schemas. [Letterly](https://help.letterly.app/rewrite-options/), [AudioPen](https://www.audiopen.ai/voice-to-text-app)

Switching needs explicit semantics. Otter replaces the previous generated content. Notta inserts another summary without overwriting the old one. Letterly saves rewrite versions. Plaud v4 separates replacing a summary from adding another artifact. Jamie can restore the original summary. Preservation of manual edits remains unverified for most products. [Otter](https://help.otter.ai/hc/en-us/articles/31402572907415-Custom-Meeting-Type-Templates), [Notta](https://support.notta.ai/hc/en-us/articles/15451756393243-Generate-AI-Notes-with-templates), [Plaud](https://support.plaud.ai/hc/en-us/articles/63431072621081-Summary-templates-on-Plaud-Web-for-v4-0-x-or-later)

## Section vocabulary

Names below are exact where shown. They are examples, not a universal recommended schema. Full source and completeness flags live in `sections-by-kind.json`.

| Kind | Verified vocabulary or explicit gap |
|---|---|
| Meeting | Notta: Summary → Chapters → Action Items. Jamie: Executive Summary → Full Summary. Otter also offers Overview, Insights and Outline. |
| 1:1 | Verified picker names include Granola “1 to 1,” Otter “1/1,” Fireflies “1:1,” Fathom “One-on-One”; full heading sequences unverified. |
| Sales/client | Notta CHAMP: Challenges → Authority → Money → Prioritization. Other sales cards expose budget, authority, needs, timeline and decision criteria. |
| Interview | Granola example: User background → Current product usage → Positive feedback and pain points; image cuts off thereafter. Hiring and research interviews are separate choices in Otter. |
| Lecture | Plaud pictured mind-map branches: Theme → Takeaways → Highlights → Chapters & Topics. These are branches, not proven text-summary headings. |
| Quick idea | AudioPen’s pictured note is prose; styles include Clear & Simple and List. No fixed idea-section sequence verified. |
| Journal/reflection | Pocket has Journaling; Letterly has Journal Entry. Bee’s daily aggregate has a takeaway plus Morning, Afternoon, Evening, distinct from a single recording. |
| Appointment | Heidi SOAP: Subjective → Objective → Assessment → Plan. This is clinician documentation, not a patient-facing appointment recap. |
| Brainstorm | Notta announces this kind; ChatGPT Record accepts brainstorms. Exact built-in section sequences unverified. |
| To-do dump | To-do List creation and List rewrite are verified. Structured task controls are clearer than evidence for a dedicated to-do-note schema. |

Sources: [Notta](https://support.notta.ai/hc/en-us/articles/15451756393243-Generate-AI-Notes-with-templates), [Jamie](https://docs.meetjamie.ai/getting-started/summary), [Granola example—third party](https://www.unite.ai/granola-review/), [Plaud](https://support.plaud.ai/hc/en-us/articles/55624401842841-How-to-Generate-a-Summary-and-Mindmap), [Bee](https://bee.computer/desktop), [Heidi](https://support.heidihealth.com/en/articles/8984082-what-are-the-different-note-templates).

## Visual treatments

Most observed formats retain headings and prose/bullets. Stronger distinctions are functional: Otter task checkboxes, Jamie assignees, Notta timestamp links, Plaud’s expandable mind map, and Bee’s day-part timeline. A template’s icon or colored preview card is not evidence that the library uses that icon or color. Dedicated flashcards, speaker-stat sections and Q&A cards were not verified. [Otter](https://help.otter.ai/hc/en-us/articles/31402572907415-Custom-Meeting-Type-Templates), [Jamie](https://docs.meetjamie.ai/getting-started/summary), [Notta](https://support.notta.ai/hc/en-us/articles/15451756393243-Generate-AI-Notes-with-templates)

## Complaints and remaining gaps

Historical Pocket community posts describe custom themes missing from regeneration and confusion between a verbatim transcript and a summary; staff subsequently reported fixes. These are anecdotes, not current reproduced defects. Heidi documents conflicting formatting instructions as a cause of unwanted bullets. [Pocket thread](https://community.heypocket.com/t/this-is-a-big-one-exciting-new-features/1097), [transcript confusion](https://community.heypocket.com/t/help-with-transcriptions/2161), [Heidi](https://support.heidihealth.com/en/articles/8974437-get-started-with-templates)

Public evidence is weakest for complete catalogs, journal/brainstorm headings, manual-edit retention, and library differentiation. Short recordings also need separate consideration: Notta requires 200 transcript characters, Notion one minute of audio, and Pixel summaries support roughly five minutes to one hour. These thresholds are not note kinds. [Notta](https://support.notta.ai/hc/en-us/articles/15451756393243-Generate-AI-Notes-with-templates), [Notion](https://www.notion.com/help/ai-meeting-notes), [Pixel](https://support.google.com/pixelphone/answer/16267698?hl=en)
