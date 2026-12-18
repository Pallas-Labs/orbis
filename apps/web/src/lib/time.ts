/** A clock time such as `6:52` or `1:10:10`. */
export const timeLabel = (seconds: number): string => {
  const whole = Math.floor(seconds);
  const hours = Math.floor(whole / 3600);
  const minutes = Math.floor((whole % 3600) / 60);
  const remainder = String(whole % 60).padStart(2, "0");

  return hours === 0
    ? `${minutes}:${remainder}`
    : `${hours}:${String(minutes).padStart(2, "0")}:${remainder}`;
};
