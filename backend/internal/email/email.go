package email

import (
	"fmt"
	"hopp-backend/internal/models"
	"html"
	"os"
	"strings"

	"github.com/labstack/echo/v4"
	resend "github.com/resend/resend-go/v2"
)

// EmailClient is an interface for sending emails
type EmailClient interface {
	SendAsync(toEmail, subject, htmlBody string)
	SendPasswordResetEmail(toEmail, resetToken string)
	SendTeamInvitationEmail(inviterName, teamName, inviteLink, toEmail string)
	SendTeamRemovalEmail(user *models.User, oldTeamName, newTeamName, appURL string)
}

// ResendEmailClient implements EmailClient using the Resend service
type ResendEmailClient struct {
	client        *resend.Client
	defaultSender string
	logger        echo.Logger
}

// NewResendEmailClient creates a new ResendEmailClient
func NewResendEmailClient(client *resend.Client, defaultSender string, logger echo.Logger) *ResendEmailClient {
	return &ResendEmailClient{
		client:        client,
		defaultSender: defaultSender,
		logger:        logger,
	}
}

// renderTemplate reads the HTML email template at templatePath and substitutes
// the given {placeholder} values.
//
// Values are HTML-escaped because the templates are plain files interpolated by
// string replacement rather than through html/template, and several values
// (names, team names) are free text the user controls. Escaping is also correct
// for the placeholders that sit inside double-quoted href attributes.
//
// The substitution is a single pass, so an escaped value can never be re-scanned
// as another placeholder.
func renderTemplate(templatePath string, values map[string]string) (string, error) {
	templateBytes, err := os.ReadFile(templatePath)
	if err != nil {
		return "", err
	}

	pairs := make([]string, 0, len(values)*2)
	for placeholder, value := range values {
		pairs = append(pairs, placeholder, html.EscapeString(value))
	}

	return strings.NewReplacer(pairs...).Replace(string(templateBytes)), nil
}

// SendAsync sends an email asynchronously
func (c *ResendEmailClient) SendAsync(toEmail, subject, htmlBody string) {
	if c == nil || c.client == nil {
		fmt.Println("Resend client not initialized, skipping email.")
		return
	}

	if c.defaultSender == "" {
		c.logger.Errorf("Resend default sender not configured, skipping email.")
		return
	}

	go func() {
		params := &resend.SendEmailRequest{
			From:    c.defaultSender,
			To:      []string{toEmail},
			Subject: subject,
			Html:    htmlBody,
		}

		_, err := c.client.Emails.Send(params)
		if err != nil {
			// Replace with proper logging
			c.logger.Errorf("Failed to send email to %s (Subject: %s): %v\n", toEmail, subject, err)
		} else {
			// Replace with proper logging
			c.logger.Infof("Email sent successfully to %s (Subject: %s)\n", toEmail, subject)
		}
	}()
}

func (c *ResendEmailClient) SendPasswordResetEmail(toEmail, resetLink string) {
	if toEmail == "" || resetLink == "" {
		c.logger.Error("Cannot send password reset email with empty email or link")
		return
	}

	htmlBody, err := renderTemplate("web/emails/hopp-password-reset.html", map[string]string{
		"{reset_link}": resetLink,
	})
	if err != nil {
		c.logger.Errorf("Failed to read password reset email template: %v", err)
		return
	}

	subject := "Hopp Password Reset Request"

	c.SendAsync(toEmail, subject, htmlBody)
}

// SendTeamInvitationEmail sends an invitation email to join a team
func (c *ResendEmailClient) SendTeamInvitationEmail(inviterName, teamName, inviteLink, toEmail string) {
	if c == nil || c.client == nil {
		fmt.Println("Resend client not initialized, skipping email.")
		return
	}

	htmlBody, err := renderTemplate("web/emails/hopp-invite-teammate.html", map[string]string{
		"{inviter_name}": inviterName,
		"{team_name}":    teamName,
		"{invite_url}":   inviteLink,
	})
	if err != nil {
		c.logger.Errorf("Failed to read team invitation email template: %v", err)
		return
	}

	subject := fmt.Sprintf("%s has invited you to join %s team - join the team", inviterName, teamName)

	c.SendAsync(toEmail, subject, htmlBody)
}

// SendTeamRemovalEmail sends an email to a user who has been removed from a team
func (c *ResendEmailClient) SendTeamRemovalEmail(user *models.User, oldTeamName, newTeamName, appURL string) {
	if user == nil {
		c.logger.Error("Cannot send team removal email to nil user")
		return
	}

	htmlBody, err := renderTemplate("web/emails/hopp-team-removed.html", map[string]string{
		"{first_name}":    user.FirstName,
		"{old_team_name}": oldTeamName,
		"{new_team_name}": newTeamName,
		"{app_url}":       appURL,
	})
	if err != nil {
		c.logger.Errorf("Failed to read team removal email template: %v", err)
		return
	}

	subject := fmt.Sprintf("Hopp: You've been removed from %s", oldTeamName)

	c.SendAsync(user.Email, subject, htmlBody)
}
