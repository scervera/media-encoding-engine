/** Whether a site is on the list: exact origins, or with one * in them. */
export function allowed(origin: string, list: string): boolean {
  return list.split(" ").some((entry) => {
    const [scheme, host] = entry.split("*") as [string, string | undefined]
    return host === undefined ? origin === entry : origin.startsWith(scheme) && origin.endsWith(host)
  })
}
