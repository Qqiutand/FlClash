package com.follow.clash.service

import android.net.ConnectivityManager
import android.net.LinkAddress
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.net.NetworkRequest
import android.os.Build
import android.os.Handler
import java.net.InetAddress

private fun formatIpv6(bytes: ByteArray): String {
    val words = IntArray(8) { i -> (bytes[i * 2].toInt() and 0xFF shl 8) or (bytes[i * 2 + 1].toInt() and 0xFF) }
    var bestStart = -1
    var bestLen = 0
    var i = 0
    while (i < 8) {
        if (words[i] == 0) {
            val start = i
            while (i < 8 && words[i] == 0) i++
            val len = i - start
            if (len >= 2 && len > bestLen) {
                bestStart = start
                bestLen = len
            }
        } else {
            i++
        }
    }
    val parts = mutableListOf<String>()
    var index = 0
    while (index < 8) {
        if (index == bestStart) {
            parts.add("")
            if (bestStart + bestLen == 8) parts.add("")
            index += bestLen
        } else {
            parts.add(words[index].toString(16))
            index++
        }
    }
    val joined = parts.joinToString(":")
    return if (bestStart == 0 && !joined.startsWith("::")) ":$joined" else joined
}

fun addressPrefixCidr(address: InetAddress, prefixLength: Int): String? {
    if (address.isLoopbackAddress || address.isLinkLocalAddress || address.isMulticastAddress) return null
    val bytes = address.address
    val maxBits = bytes.size * 8
    if (prefixLength <= 0 || prefixLength > maxBits) return null
    val network = bytes.clone()
    for (bit in prefixLength until maxBits) {
        network[bit / 8] = (network[bit / 8].toInt() and (0x80 shr bit % 8).inv()).toByte()
    }
    val host = if (network.size == 16) formatIpv6(network) else InetAddress.getByAddress(network).hostAddress
    return "$host/$prefixLength"
}

fun linkAddressesToCidrs(addresses: Iterable<Pair<InetAddress, Int>>): List<String> = addresses
    .mapNotNull { (address, prefix) -> addressPrefixCidr(address, prefix) }
    .distinct()
    .sorted()

fun linkAddressCidr(linkAddress: LinkAddress): String? =
    runCatching { addressPrefixCidr(linkAddress.address, linkAddress.prefixLength) }.getOrNull()

fun linkSubnets(linkProperties: LinkProperties): List<String> =
    runCatching { linkProperties.linkAddresses.mapNotNull(::linkAddressCidr).distinct().sorted() }
        .getOrDefault(emptyList())

fun physicalSubnetsOf(addresses: Iterable<String>): List<String> = addresses
    .mapNotNull { entry ->
        val slash = entry.lastIndexOf('/')
        if (slash < 0) return@mapNotNull null
        val ip = runCatching { InetAddress.getByName(entry.substring(0, slash)) }.getOrNull()
            ?: return@mapNotNull null
        addressPrefixCidr(ip, entry.substring(slash + 1).toIntOrNull() ?: return@mapNotNull null)
    }
    .distinct()
    .sorted()

/**
 * Tracks prefixes of underlying physical networks (`NET_CAPABILITY_NOT_VPN`) so
 * the VPN route table never claims the Wi-Fi or cellular subnet it runs over.
 */
class PhysicalSubnetTracker(
    private val connectivity: ConnectivityManager,
    private val handler: Handler? = null,
    private val onChanged: (List<String>) -> Unit = {},
) {
    private val lock = Any()
    private val prefixes = mutableMapOf<Network, List<String>>()
    private val callback = object : ConnectivityManager.NetworkCallback() {
        override fun onAvailable(network: Network) {
            runCatching { refresh(network) }
        }

        override fun onCapabilitiesChanged(network: Network, capabilities: NetworkCapabilities) {
            runCatching {
                if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) {
                    remove(network)
                    return
                }
                refresh(network)
            }
        }

        override fun onLinkPropertiesChanged(network: Network, linkProperties: LinkProperties) {
            runCatching { put(network, linkSubnets(linkProperties)) }
        }

        override fun onLost(network: Network) {
            runCatching { remove(network) }
        }
    }

    @Volatile
    private var registered = false

    fun start() {
        synchronized(lock) {
            if (registered) return
            registered = true
        }
        val request = NetworkRequest.Builder()
            .addCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            .addCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)
            .build()
        runCatching {
            seedActiveNetworks()
            if (handler != null && Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                connectivity.registerNetworkCallback(request, callback, handler)
            } else {
                connectivity.registerNetworkCallback(request, callback)
            }
        }
    }

    fun stop() {
        synchronized(lock) {
            if (!registered) return
            registered = false
            prefixes.clear()
        }
        runCatching { connectivity.unregisterNetworkCallback(callback) }
    }

    fun currentSubnets(): List<String> = synchronized(lock) {
        prefixes.values.flatten().distinct().sorted()
    }

    private fun seedActiveNetworks() {
        val active = runCatching { connectivity.activeNetwork }.getOrNull() ?: return
        val capabilities = runCatching { connectivity.getNetworkCapabilities(active) }.getOrNull() ?: return
        if (!capabilities.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN)) return
        val link = runCatching { connectivity.getLinkProperties(active) }.getOrNull() ?: return
        val subnets = linkSubnets(link)
        synchronized(lock) {
            prefixes[active] = subnets
        }
    }

    private fun refresh(network: Network) {
        val capabilities = runCatching { connectivity.getNetworkCapabilities(network) }.getOrNull()
        if (capabilities?.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) == false) {
            remove(network)
            return
        }
        val link = runCatching { connectivity.getLinkProperties(network) }.getOrNull() ?: return
        put(network, linkSubnets(link))
    }

    private fun put(network: Network, subnets: List<String>) {
        val next = synchronized(lock) {
            if (prefixes[network] == subnets) return
            prefixes[network] = subnets
            prefixes.values.flatten().distinct().sorted()
        }
        runCatching { onChanged(next) }
    }

    private fun remove(network: Network) {
        val next = synchronized(lock) {
            if (prefixes.remove(network) == null) return
            prefixes.values.flatten().distinct().sorted()
        }
        runCatching { onChanged(next) }
    }
}
