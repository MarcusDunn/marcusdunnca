# ---------------------------------------------------------------------------
# Mail for marcusdunn.ca at Migadu.
#
# Today Cloudflare Email Routing receives the domain's mail and forwards it to
# Gmail. It owns the apex MX records, its SPF record and its DKIM key
# (cf2024-1._domainkey), and it deletes them when it is disabled, even if they
# were edited. So those stay out of OpenTofu.
#
# The first part of this file holds the Migadu records that do not change where
# mail goes: the ownership check, the DKIM/ARC keys and the client
# autoconfiguration. The MX, SPF and DMARC records at the end make the switch.
#
# The values are from the domain's DNS Setup Instructions in the Migadu admin
# panel. Migadu rotates among the three DKIM keys itself, so all three stay.
# ---------------------------------------------------------------------------

locals {
  mail_domain  = "marcusdunn.ca"
  mail_comment = "Managed by OpenTofu: marcusdunnca/infra/mail.tf (Migadu)"

  # Every SRV record points at a Migadu host with priority 0 and weight 1.
  migadu_srv = {
    "_autodiscover._tcp" = { port = 443, target = "autodiscover.migadu.com" }
    "_submissions._tcp"  = { port = 465, target = "smtp.migadu.com" }
    "_imaps._tcp"        = { port = 993, target = "imap.migadu.com" }
    "_pop3s._tcp"        = { port = 995, target = "pop.migadu.com" }
  }
}

# Proves to Migadu that the domain is ours. Migadu says to keep it for as long
# as the domain is with them.
resource "cloudflare_dns_record" "migadu_verification" {
  zone_id = var.cloudflare_zone_id
  name    = local.mail_domain
  type    = "TXT"
  # Cloudflare stores TXT content in quotes. Without them every plan shows a
  # change.
  content = "\"hosted-email-verify=dmy248ik\""
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment
}

resource "cloudflare_dns_record" "migadu_dkim" {
  for_each = toset(["key1", "key2", "key3"])

  zone_id = var.cloudflare_zone_id
  name    = "${each.key}._domainkey.${local.mail_domain}"
  type    = "CNAME"
  content = "${each.key}.${local.mail_domain}._domainkey.migadu.com"
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment
}

# Thunderbird's autoconfig.
resource "cloudflare_dns_record" "migadu_autoconfig" {
  zone_id = var.cloudflare_zone_id
  name    = "autoconfig.${local.mail_domain}"
  type    = "CNAME"
  content = "autoconfig.migadu.com"
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment
}

# Outlook's autodiscover, and the RFC 6186 records that other clients read.
resource "cloudflare_dns_record" "migadu_srv" {
  for_each = local.migadu_srv

  zone_id = var.cloudflare_zone_id
  name    = "${each.key}.${local.mail_domain}"
  type    = "SRV"
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment

  data = {
    priority = 0
    weight   = 1
    port     = each.value.port
    target   = each.value.target
  }
}

# ---------------------------------------------------------------------------
# The switch: these records send marcusdunn.ca's mail to Migadu.
#
# Apply them only with Cloudflare Email Routing's records unlocked, in this
# order, so no mail is lost:
#   1. Cloudflare dashboard, Email Routing, Settings: unlock the MX records.
#   2. Merge this change. The Migadu MX records now sit beside Cloudflare's.
#   3. Delete the route1, route2 and route3.mx.cloudflare.net MX records.
#   4. Wait 15 minutes with Email Routing still on, for senders that cached
#      the old MX.
#   5. Disable Email Routing. That removes its SPF record and its DKIM key,
#      which leaves the SPF record below as the only one.
#   6. In the Migadu admin panel, run the DNS checks and activate the domain.
# Between steps 2 and 5 the apex has two SPF records. Nothing sends as
# marcusdunn.ca before Migadu is active, so that does no harm.
# ---------------------------------------------------------------------------

resource "cloudflare_dns_record" "migadu_mx" {
  for_each = {
    "aspmx1.migadu.com" = 10
    "aspmx2.migadu.com" = 20
  }

  zone_id  = var.cloudflare_zone_id
  name     = local.mail_domain
  type     = "MX"
  content  = each.key
  priority = each.value
  ttl      = local.cloudflare_auto_ttl
  proxied  = false
  comment  = local.mail_comment
}

resource "cloudflare_dns_record" "migadu_spf" {
  zone_id = var.cloudflare_zone_id
  name    = local.mail_domain
  type    = "TXT"
  content = "\"v=spf1 include:spf.migadu.com -all\""
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment
}

# Migadu's suggested starting policy. Move to p=reject once mail from Migadu
# has passed cleanly for a few weeks.
resource "cloudflare_dns_record" "migadu_dmarc" {
  zone_id = var.cloudflare_zone_id
  name    = "_dmarc.${local.mail_domain}"
  type    = "TXT"
  content = "\"v=DMARC1; p=quarantine;\""
  ttl     = local.cloudflare_auto_ttl
  proxied = false
  comment = local.mail_comment
}
