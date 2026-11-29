#------------------------------------------------------------------------------
# Private deployment runners (optional): github_runner_network.
#
# Backends in this landing zone have public network access off, so GitHub's
# shared runners can't reach them. GitHub-hosted runners can instead be
# injected into a subnet here: they run the approved deployment pipeline and
# reach the private endpoints over the peering.
#
# GitHub doesn't offer this in every region (not South Africa North), so the
# runners get their own small VNet in a supported region, peered to the spoke,
# with a NAT gateway as their one, fixed egress address. The org side (network
# configuration, runner group restricted to the approved workflows) is in the
# platform repository: deployment_runners in platform.auto.tfvars.
#------------------------------------------------------------------------------
locals {
  runners_enabled = var.github_runner_network != null
  runners_region = local.runners_enabled ? lookup({
    swedencentral      = "sdc"
    westeurope         = "weu"
    northeurope        = "neu"
    uksouth            = "uks"
    ukwest             = "ukw"
    francecentral      = "frc"
    germanywestcentral = "gwc"
    switzerlandnorth   = "szn"
  }, var.github_runner_network.location, var.github_runner_network.location) : null
  runners_suffix = local.runners_enabled ? "${var.environment}-${local.runners_region}${var.unique_suffix}" : null
}

resource "azurerm_virtual_network" "runners" {
  count = local.runners_enabled ? 1 : 0

  name                = "vnet-ai-runners-${local.runners_suffix}"
  location            = var.github_runner_network.location
  resource_group_name = azurerm_resource_group.network.name
  address_space       = [var.github_runner_network.address_space]
  tags                = local.tags
}

resource "azurerm_subnet" "runners" {
  count = local.runners_enabled ? 1 : 0

  name                            = "snet-ai-runners-${local.runners_suffix}"
  resource_group_name             = azurerm_resource_group.network.name
  virtual_network_name            = azurerm_virtual_network.runners[0].name
  address_prefixes                = [var.github_runner_network.address_space]
  default_outbound_access_enabled = false

  delegation {
    name = "github-network-settings"

    service_delegation {
      name    = "GitHub.Network/networkSettings"
      actions = ["Microsoft.Network/virtualNetworks/subnets/join/action"]
    }
  }
}

# Runners keep the default rules (no inbound from the internet; outbound to
# the VNet and the internet, through the NAT gateway). Tighten outbound to
# GitHub's published endpoints with the rule set in GitHub's documentation.
resource "azurerm_network_security_group" "runners" {
  count = local.runners_enabled ? 1 : 0

  name                = "nsg-ai-runners-${local.runners_suffix}"
  location            = var.github_runner_network.location
  resource_group_name = azurerm_resource_group.network.name
  tags                = local.tags
}

resource "azurerm_subnet_network_security_group_association" "runners" {
  count = local.runners_enabled ? 1 : 0

  subnet_id                 = azurerm_subnet.runners[0].id
  network_security_group_id = azurerm_network_security_group.runners[0].id
}

# One fixed egress address: what a target outside Azure allowlists.
resource "azurerm_public_ip" "runners" {
  count = local.runners_enabled ? 1 : 0

  name                = "pip-ai-runners-${local.runners_suffix}"
  location            = var.github_runner_network.location
  resource_group_name = azurerm_resource_group.network.name
  allocation_method   = "Static"
  sku                 = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway" "runners" {
  count = local.runners_enabled ? 1 : 0

  name                = "ng-ai-runners-${local.runners_suffix}"
  location            = var.github_runner_network.location
  resource_group_name = azurerm_resource_group.network.name
  sku_name            = "Standard"
  tags                = local.tags
}

resource "azurerm_nat_gateway_public_ip_association" "runners" {
  count = local.runners_enabled ? 1 : 0

  nat_gateway_id       = azurerm_nat_gateway.runners[0].id
  public_ip_address_id = azurerm_public_ip.runners[0].id
}

resource "azurerm_subnet_nat_gateway_association" "runners" {
  count = local.runners_enabled ? 1 : 0

  subnet_id      = azurerm_subnet.runners[0].id
  nat_gateway_id = azurerm_nat_gateway.runners[0].id
}

# Runner VNet <-> spoke: the runners reach the private endpoints, nothing is
# forwarded or gateway-routed through either side.
resource "azurerm_virtual_network_peering" "runners_to_spoke" {
  count = local.runners_enabled ? 1 : 0

  name                      = "peer-ai-runners-to-spoke-${local.suffix}"
  resource_group_name       = azurerm_resource_group.network.name
  virtual_network_name      = azurerm_virtual_network.runners[0].name
  remote_virtual_network_id = azurerm_virtual_network.spoke.id
  allow_forwarded_traffic   = false
}

resource "azurerm_virtual_network_peering" "spoke_to_runners" {
  count = local.runners_enabled ? 1 : 0

  name                      = "peer-ai-spoke-to-runners-${local.suffix}"
  resource_group_name       = azurerm_resource_group.network.name
  virtual_network_name      = azurerm_virtual_network.spoke.name
  remote_virtual_network_id = azurerm_virtual_network.runners[0].id
  allow_forwarded_traffic   = false
}

# The runners resolve the private endpoints through the same zones as the
# spoke. Zones reused from a hub are linked by the hub's owner.
resource "azurerm_private_dns_zone_virtual_network_link" "runners" {
  for_each = local.runners_enabled ? local.zones_to_create : {}

  name                 = "link-${each.key}-runners-${local.runners_suffix}"
  private_dns_zone_id  = azurerm_private_dns_zone.this[each.key].id
  virtual_network_id   = azurerm_virtual_network.runners[0].id
  registration_enabled = false
  tags                 = local.tags
}

# The GitHub side of the subnet. Its GitHubId tag is what the org's network
# configuration is created with (Org settings > Hosted compute networking).
resource "azapi_resource" "github_network_settings" {
  count = local.runners_enabled ? 1 : 0

  type                      = "GitHub.Network/networkSettings@2024-04-02"
  name                      = "ghns-ai-runners-${local.runners_suffix}"
  parent_id                 = azurerm_resource_group.network.id
  location                  = var.github_runner_network.location
  schema_validation_enabled = false
  tags                      = local.tags

  body = {
    properties = {
      subnetId   = azurerm_subnet.runners[0].id
      businessId = var.github_runner_network.github_business_id
    }
  }

  response_export_values = ["tags.GitHubId"]

  depends_on = [azurerm_subnet_nat_gateway_association.runners, azurerm_subnet_network_security_group_association.runners]
}
