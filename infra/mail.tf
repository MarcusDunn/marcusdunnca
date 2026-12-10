# ---------------------------------------------------------------------------
# Mail for marcusdunn.ca at Migadu.
#
# Today Cloudflare Email Routing receives the domain's mail and forwards it to
# Gmail. It owns the apex MX records, its SPF record and its DKIM key
# (cf2024-1._domainkey), and it deletes them when it is disabled, even if they
# were edited. So those stay out of OpenTofu.
#
# This file holds only the Migadu records that do not change where mail goes:
# the ownership check, the DKIM/ARC keys and the client autoconfiguration. They
# can sit beside Email Routing without effect. The MX, SPF and DMARC records
# come in a later change, at the switch.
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
