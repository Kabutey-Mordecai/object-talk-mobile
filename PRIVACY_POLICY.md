# Privacy Policy — Object Talk

**Last updated:** December 2026

Object Talk ("the App") brings everyday objects to life using AI vision, character dialogue, and expressive voice synthesis. This Privacy Policy explains what data the App uses and how it is protected.

## 1. Data We Access & Why

- **Camera (`android.permission.CAMERA`)**: Used only when you actively open the scanner and tap the shutter to capture an object. Captured cutouts and frames are saved locally on your device so you can revisit your objects.
- **Microphone (`android.permission.RECORD_AUDIO`)**: Used only when you tap the microphone or enable hands-free voice chat to speak to your objects. Speech is transcribed using your device's speech recognition service.
- **Google Sign-In / Firebase Authentication**: Used to identify your account (name, email, profile photo) and optionally sync your saved object metadata across your devices via Cloud Firestore.
- **AI Processing**: When you scan an object or chat with it, the captured image or conversation text is sent securely over HTTPS to Google Gemini (via Firebase AI Logic) and, for African language/Pidgin voice synthesis, to Khaya AI and/or YarnGPT text-to-speech services. We do not sell your data or use it for third-party advertising.
- **Photos / Videos (`MediaStore`)**: When you explicitly tap **Export MP4** or **Save MP4**, the App saves the exported video into your device's `Movies/Object Talk` album so you can view or share it.

## 2. Data Storage & Deletion

- Saved object cutouts, group banter transcripts, audio clips, and exported MP4 videos are stored **locally on your device**.
- You can delete any saved object or saved meeting anytime inside the App (hold an object card → **Remove object**, or tap the delete icon on any meeting).
- Signing out clears your active session. To request full deletion of any synced Firestore metadata associated with your account, contact us via the repository or developer email listed on the Google Play Store listing.

## 3. Children's Privacy

Object Talk is not directed at children under 13, and we do not knowingly collect personal information from children under 13.

## 4. Contact

If you have any questions about this Privacy Policy, please contact the developer via the support email on the Object Talk Google Play Store listing.
