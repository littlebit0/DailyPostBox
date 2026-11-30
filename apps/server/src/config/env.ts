import { z } from "zod";

// Local development uses this file so OAuth credentials do not need to be
// placed in a shell command every time the mail server starts.
try {
  process.loadEnvFile(".env");
} catch {
  // A .env file is optional; deployment environments provide real variables.
}

const envSchema = z.object({
  PORT: z.coerce.number().default(4000),
  // Local only by default; containers set HOST=0.0.0.0 (see Dockerfile).
  HOST: z.string().default("127.0.0.1"),
  DATABASE_URL: z.string().optional(),
  DATA_FILE_PATH: z.string().optional(),
  ENCRYPTION_MASTER_KEY: z.string().optional(),
  PUSH_PROVIDER: z.enum(["fcm", "apns", "web-push", "noop"]).default("noop"),
  APNS_KEY_PATH: z.string().optional(),
  APNS_KEY_ID: z.string().optional(),
  APNS_TEAM_ID: z.string().optional(),
  APNS_TOPIC: z.string().default("com.dailypostbox.app"),
  APNS_PRODUCTION: z.enum(["true", "false"]).default("false"),
  // Firebase service account JSON key; enables Android push (FCM HTTP v1).
  FCM_SERVICE_ACCOUNT_PATH: z.string().optional(),
  OAUTH_REDIRECT_BASE_URL: z.string().url().default("https://api.dailypostbox.com"),
  GOOGLE_OAUTH_CLIENT_ID: z.string().optional(),
  GOOGLE_OAUTH_CLIENT_SECRET: z.string().optional(),
  OUTLOOK_OAUTH_CLIENT_ID: z.string().optional(),
  OUTLOOK_OAUTH_CLIENT_SECRET: z.string().optional(),
  AI_SUMMARY_ENABLED: z.enum(["true", "false"]).default("false"),
  ANTHROPIC_API_KEY: z.string().optional(),
  AI_MODEL: z.string().default("claude-haiku-5-5")
});

export const env = envSchema.parse(process.env);
