package config

import (
	"fmt"
	"os"
	"strconv"
	"strings"

	"github.com/joho/godotenv"
)

type Config struct {
	Server struct {
		Port string
		Host string
		TLS  struct {
			Enabled  bool
			CertFile string
			KeyFile  string
		}
		DeployDomain string
		Debug        bool
	}
	Auth struct {
		GoogleKey      string
		GoogleSecret   string
		GoogleRedirect string
		SlackKey       string
		SlackSecret    string
		SlackRedirect  string
		GitHubKey      string
		GitHubSecret   string
		GitHubRedirect string
		CallbackURL    string
		SessionSecret  string
		// OIDC configures an optional generic OpenID Connect provider.
		OIDC struct {
			IssuerURL    string
			ClientID     string
			ClientSecret string // optional, public clients rely on PKCE alone
			DisplayName  string // label of the login button
			Redirect     string
			// SingleTeam puts new OIDC users without an invitation into one
			// shared team, created by the first of them, instead of giving
			// each their own.
			SingleTeam bool
		}
	}
	Livekit struct {
		APIKey    string
		Secret    string
		ServerURL string
	}
	SlackApp struct {
		ClientID           string
		ClientSecret       string
		RedirectURL        string
		SigningSecret      string
		TokenEncryptionKey string
	}
	Database struct {
		DSN      string
		RedisURI string
	}
	Telegram struct {
		BotToken string
		ChatID   string
	}
	Resend struct {
		APIKey        string
		DefaultSender string
	}
	Sentry struct {
		DSN string
	}
	Stripe struct {
		SecretKey         string
		PublishableKey    string
		WebhookSecret     string
		PaidPriceID       string // Price ID for monthly paid tier
		PaidYearlyPriceID string // Price ID for yearly paid tier
		SuccessURL        string
		CancelURL         string
		// TrialPeriodDays is the length of the card-on-file trial Stripe starts
		// at checkout. Set to 0 to disable the trial (charge immediately).
		TrialPeriodDays int64
	}
	Turnstile struct {
		SecretKey string
	}
	// APNs wakes the iPhone app for an incoming call with a VoIP push.
	// Without a key, calls only ring where the app is open.
	APNs struct {
		Key    []byte // the .p8 key's PEM
		KeyID  string
		TeamID string
		Topic  string // the iPhone app's bundle id plus ".voip"
	}
}

func Load() (*Config, error) {

	envStack := os.Getenv("ENV_STACK")

	if envStack != "" {
		filePath := "./env-files/.env." + envStack
		err := godotenv.Load(
			filePath)
		if err != nil {
			fmt.Printf("Error loading .env file: %s\n", err)
		}

		// Load internal one, from maintainer's team to avoid pushing to git
		internalFilePath := "./env-files/.env.internal"
		err = godotenv.Load(internalFilePath)
		if err != nil {
			fmt.Printf("Error loading .env.internal file: %s\n", err)
		}
	}

	// Load configuration from environment variables or config file
	// You might want to use viper here
	// Load configuration from environment variables or config file
	// You might want to use viper here
	c := &Config{}

	// Server configuration with environment variable support
	c.Server.Port = os.Getenv("SERVER_PORT")
	if c.Server.Port == "" {
		c.Server.Port = "1926"
	}

	c.Server.Host = os.Getenv("SERVER_HOST")
	if c.Server.Host == "" {
		c.Server.Host = "localhost"
	}

	c.Server.DeployDomain = os.Getenv("DEPLOY_DOMAIN")
	if c.Server.DeployDomain == "" {
		c.Server.DeployDomain = c.Server.Host + ":" + c.Server.Port
	}

	c.Server.Debug = os.Getenv("ENABLE_DEBUG_ENDPOINTS") == "true"

	// TLS Configuration
	useTLS := os.Getenv("USE_TLS")
	c.Server.TLS.Enabled = useTLS != "false" && useTLS != "0"
	c.Server.TLS.CertFile = "./certs/localhost.pem"
	c.Server.TLS.KeyFile = "./certs/localhost-key.pem"

	c.Auth.SessionSecret = os.Getenv("SESSION_SECRET")
	if c.Auth.SessionSecret == "" {
		return nil, fmt.Errorf("SESSION_SECRET is required and must not be empty")
	}

	c.Auth.GoogleKey = os.Getenv("GOOGLE_KEY")
	c.Auth.GoogleSecret = os.Getenv("GOOGLE_SECRET")
	c.Auth.GoogleRedirect = fmt.Sprintf("https://%s/api/auth/social/google/callback", c.Server.DeployDomain)

	c.Auth.SlackKey = os.Getenv("SLACK_KEY")
	c.Auth.SlackSecret = os.Getenv("SLACK_SECRET")
	c.Auth.SlackRedirect = fmt.Sprintf("https://%s/api/auth/social/slack/callback", c.Server.DeployDomain)

	c.Auth.GitHubKey = os.Getenv("GITHUB_KEY")
	c.Auth.GitHubSecret = os.Getenv("GITHUB_SECRET")
	c.Auth.GitHubRedirect = fmt.Sprintf("https://%s/api/auth/social/github/callback", c.Server.DeployDomain)

	// Must match the issuer in the discovery document exactly, including any trailing slash.
	c.Auth.OIDC.IssuerURL = os.Getenv("OIDC_ISSUER_URL")
	c.Auth.OIDC.ClientID = os.Getenv("OIDC_CLIENT_ID")
	c.Auth.OIDC.ClientSecret = os.Getenv("OIDC_CLIENT_SECRET")
	c.Auth.OIDC.DisplayName = os.Getenv("OIDC_DISPLAY_NAME")
	if c.Auth.OIDC.DisplayName == "" {
		c.Auth.OIDC.DisplayName = "SSO"
	}
	c.Auth.OIDC.Redirect = fmt.Sprintf("https://%s/api/auth/social/oidc/callback", c.Server.DeployDomain)
	c.Auth.OIDC.SingleTeam = os.Getenv("OIDC_SINGLE_TEAM") == "true"

	c.Database.DSN = os.Getenv("DATABASE_DSN")
	c.Database.RedisURI = os.Getenv("REDIS_URI")

	c.Livekit.APIKey = os.Getenv("LIVEKIT_API_KEY")
	c.Livekit.Secret = os.Getenv("LIVEKIT_API_SECRET")
	c.Livekit.ServerURL = os.Getenv("LIVEKIT_SERVER_URL")

	// Slack App configuration
	c.SlackApp.ClientID = os.Getenv("SLACK_APP_CLIENT_ID")
	c.SlackApp.ClientSecret = os.Getenv("SLACK_APP_CLIENT_SECRET")
	c.SlackApp.RedirectURL = fmt.Sprintf("https://%s/api/slack/oauth/callback", c.Server.DeployDomain)
	c.SlackApp.SigningSecret = os.Getenv("SLACK_SIGNING_SECRET")
	c.SlackApp.TokenEncryptionKey = os.Getenv("SLACK_TOKEN_ENCRYPTION_KEY")

	c.Telegram.BotToken = os.Getenv("TELEGRAM_BOT_TOKEN")
	c.Telegram.ChatID = os.Getenv("TELEGRAM_CHAT_ID")

	c.Resend.APIKey = os.Getenv("RESEND_API_KEY")
	c.Resend.DefaultSender = os.Getenv("RESEND_DEFAULT_SENDER")
	if c.Resend.DefaultSender == "" {
		c.Resend.DefaultSender = "noreply@gethopp.app"
	}

	c.Sentry.DSN = os.Getenv("SENTRY_DSN")

	// Stripe configuration
	c.Stripe.SecretKey = os.Getenv("STRIPE_SECRET_KEY")
	c.Stripe.PublishableKey = os.Getenv("STRIPE_PUBLISHABLE_KEY")
	c.Stripe.WebhookSecret = os.Getenv("STRIPE_WEBHOOK_SECRET")
	c.Stripe.PaidPriceID = os.Getenv("STRIPE_PAID_PRICE_ID")
	c.Stripe.PaidYearlyPriceID = os.Getenv("STRIPE_PAID_YEARLY_PRICE_ID")

	// Card-on-file trial length. Defaults to 14 days; STRIPE_TRIAL_PERIOD_DAYS=0
	// disables the trial so checkout charges immediately.
	c.Stripe.TrialPeriodDays = 14
	if v := os.Getenv("STRIPE_TRIAL_PERIOD_DAYS"); v != "" {
		days, err := strconv.ParseInt(v, 10, 64)
		if err != nil || days < 0 {
			fmt.Printf("WARNING: STRIPE_TRIAL_PERIOD_DAYS must be a non-negative integer, got: %s. Falling back to 14.\n", v)
		} else {
			c.Stripe.TrialPeriodDays = days
		}
	}

	for _, entry := range []struct{ name, val string }{
		{"STRIPE_PAID_PRICE_ID", c.Stripe.PaidPriceID},
		{"STRIPE_PAID_YEARLY_PRICE_ID", c.Stripe.PaidYearlyPriceID},
	} {
		if entry.val != "" && !strings.HasPrefix(entry.val, "price_") {
			fmt.Printf("WARNING: %s should start with 'price_', but got: %s\n", entry.name, entry.val)
			fmt.Println("Please check your Stripe dashboard for the correct Price ID (not Product ID)")
			return c, fmt.Errorf("%s should start with 'price_', but got: %s", entry.name, entry.val)
		}
	}

	c.Stripe.SuccessURL = fmt.Sprintf("https://%s/subscription/success", c.Server.DeployDomain)
	c.Stripe.CancelURL = fmt.Sprintf("https://%s/subscription/cancel", c.Server.DeployDomain)

	c.Turnstile.SecretKey = os.Getenv("CLOUDFLARE_SECRET_KEY")

	if err := loadAPNs(c); err != nil {
		return c, err
	}

	return c, nil
}

// loadAPNs reads the APNs key from APNS_KEY_FILE, or from APNS_KEY: the
// .p8 file's contents, or just its base64 lines run together, which fit on
// one line of an .env file.
func loadAPNs(c *Config) error {
	key := []byte(os.Getenv("APNS_KEY"))
	if path := os.Getenv("APNS_KEY_FILE"); path != "" {
		data, err := os.ReadFile(path)
		if err != nil {
			return fmt.Errorf("reading APNS_KEY_FILE: %w", err)
		}
		key = data
	}
	text := strings.TrimSpace(string(key))
	switch {
	case text == "":
		return nil
	case strings.Contains(text, "BEGIN"):
		text = strings.ReplaceAll(text, `\n`, "\n")
	default:
		text = "-----BEGIN PRIVATE KEY-----\n" + text + "\n-----END PRIVATE KEY-----"
	}
	c.APNs.Key = []byte(text)
	c.APNs.KeyID = os.Getenv("APNS_KEY_ID")
	c.APNs.TeamID = os.Getenv("APNS_TEAM_ID")
	c.APNs.Topic = os.Getenv("APNS_TOPIC")
	if c.APNs.Topic == "" {
		// 360GEO's iPhone app (apple/project.yml).
		c.APNs.Topic = "nl.360geo.hopp.mobile.voip"
	}
	if c.APNs.KeyID == "" || c.APNs.TeamID == "" {
		return fmt.Errorf("an APNs key needs APNS_KEY_ID and APNS_TEAM_ID")
	}
	return nil
}

// IsTurnstileEnabled reports whether Cloudflare Turnstile verification is
// configured. Self-hosted deployments without CLOUDFLARE_SECRET_KEY skip
// verification so email/password auth remains usable, mirroring IsStripeEnabled.
func (c *Config) IsTurnstileEnabled() bool {
	return c.Turnstile.SecretKey != ""
}

// IsStripeEnabled reports whether Stripe billing is configured. Self-hosted
// deployments without STRIPE_SECRET_KEY bypass the trial guard and are treated
// as Pro.
func (c *Config) IsStripeEnabled() bool {
	return c.Stripe.SecretKey != ""
}

// IsOIDCConfigured reports whether the generic OpenID Connect provider is
// configured. Only the issuer and client ID are required.
func (c *Config) IsOIDCConfigured() bool {
	return c.Auth.OIDC.IssuerURL != "" && c.Auth.OIDC.ClientID != ""
}
